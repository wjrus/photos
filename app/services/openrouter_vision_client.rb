require "base64"
require "json"
require "net/http"
require "time"

class OpenrouterVisionClient
  class Error < StandardError
    attr_reader :details

    def initialize(message, details: {})
      super(message)
      @details = details
    end
  end

  class RetryableError < Error
    attr_reader :retry_after

    def initialize(message, retry_after: nil, details: {})
      super(message, details:)
      @retry_after = retry_after
    end
  end

  ENDPOINT = URI("https://openrouter.ai/api/v1/chat/completions")
  DEFAULT_MODEL = "qwen/qwen3-vl-30b-a3b-instruct".freeze
  DEFAULT_MAX_TOKENS = 768
  MAX_CAPTION_LENGTH = 600
  MAX_TAGS = 12
  MAX_TAG_LENGTH = 40
  MAX_READABLE_TEXT_ITEMS = 8
  MAX_READABLE_TEXT_LENGTH = 120
  PEOPLE_PRESENT_DESCRIPTION = "True if any actual person is visible, including a partial figure or someone in the background. Otherwise false. Do not identify anyone.".freeze
  DEFAULT_PROMPT = <<~PROMPT.strip.freeze
    Describe the image accurately in 1-2 natural sentences. Mention people, setting, actions, notable objects, and clearly readable text only when they are visibly present. Never state what the image does not contain in the caption, and omit categories that do not apply to that description. Do not speculate, identify people by name, or infer sensitive traits.

    Do not transcribe text-heavy documents, screens, signs, or menus in full. Include at most 8 representative readable text snippets, each no longer than 120 characters.

    Return JSON with exactly these fields:
    - caption: the 1-2 sentence description
    - tags: an array of up to 12 short, lowercase visual search terms
    - readable_text: an array of short strings that are clearly readable in the image
    - people_present: #{PEOPLE_PRESENT_DESCRIPTION}
  PROMPT

  attr_reader :max_tokens, :model

  def initialize(
    api_key: ENV["OPENROUTER_API_KEY"],
    model: ENV.fetch("OPENROUTER_VISION_MODEL", DEFAULT_MODEL),
    prompt: ENV.fetch("OPENROUTER_VISION_PROMPT", DEFAULT_PROMPT),
    open_timeout: ENV.fetch("OPENROUTER_OPEN_TIMEOUT", 10).to_i,
    read_timeout: ENV.fetch("OPENROUTER_READ_TIMEOUT", 120).to_i
  )
    @api_key = api_key.to_s
    @model = model
    @prompt = prompt
    @open_timeout = open_timeout
    @read_timeout = read_timeout
    @max_tokens = ENV.fetch("OPENROUTER_MAX_TOKENS", DEFAULT_MAX_TOKENS).to_i
  end

  def configured?
    @api_key.present?
  end

  def analyze(
    image_bytes:,
    content_type: "image/jpeg",
    context: {},
    max_tokens: @max_tokens,
    ignored_providers: [],
    allow_caption_recovery: false
  )
    raise Error, "OPENROUTER_API_KEY is not configured" unless configured?

    response = perform_request(request_body(image_bytes:, content_type:, context:, max_tokens:, ignored_providers:))
    body = parse_response(response)
    content = body.dig("choices", 0, "message", "content")
    diagnostics = response_diagnostics(body, content:).merge(
      "requested_max_tokens" => max_tokens,
      "ignored_providers" => ignored_providers.presence
    ).compact
    result = parse_content(content, diagnostics:, allow_caption_recovery:)
    usage = body.fetch("usage", {})

    {
      "request_id" => body["id"],
      "model" => body["model"].presence || model,
      "provider" => body["provider"],
      "caption" => result.fetch("caption").to_s.strip.first(MAX_CAPTION_LENGTH),
      "tags" => Array(result["tags"])
        .filter_map { |tag| tag.to_s.strip.downcase.first(MAX_TAG_LENGTH).presence }
        .uniq
        .first(MAX_TAGS),
      "readable_text" => Array(result["readable_text"])
        .filter_map { |text| text.to_s.strip.first(MAX_READABLE_TEXT_LENGTH).presence }
        .uniq
        .first(MAX_READABLE_TEXT_ITEMS),
      "people_present" => result["people_present"].presence_in([ true, false ]),
      "recovered_from_invalid_json" => result["_recovered_from_invalid_json"] == true,
      "input_tokens" => usage["prompt_tokens"],
      "output_tokens" => usage["completion_tokens"],
      "cost" => usage["cost"],
      "raw" => body
    }.tap do |normalized|
      if normalized.fetch("caption").blank?
        raise RetryableError.new("OpenRouter response did not include a caption", details: diagnostics)
      end
    end
  end

  private

  def request_body(image_bytes:, content_type: "image/jpeg", context: {}, max_tokens: @max_tokens, ignored_providers: [])
    {
      model: model,
      messages: [
        {
          role: "user",
          content: [
            { type: "text", text: prompt_with_context(context) },
            {
              type: "image_url",
              image_url: { url: "data:#{content_type};base64,#{Base64.strict_encode64(image_bytes)}" }
            }
          ]
        }
      ],
      temperature: 0.1,
      max_tokens:,
      response_format: {
        type: "json_schema",
        json_schema: {
          name: "photo_vision_caption",
          strict: true,
          schema: {
            type: "object",
            properties: {
              caption: {
                type: "string",
                maxLength: MAX_CAPTION_LENGTH,
                description: "An accurate 1-2 sentence description mentioning only content visibly present in the image, without statements about absent content."
              },
              tags: {
                type: "array",
                description: "Up to 12 short lowercase visual search terms.",
                maxItems: MAX_TAGS,
                items: { type: "string", maxLength: MAX_TAG_LENGTH }
              },
              readable_text: {
                type: "array",
                description: "Up to 8 representative short strings that are clearly readable in the image, never a full transcription.",
                maxItems: MAX_READABLE_TEXT_ITEMS,
                items: { type: "string", maxLength: MAX_READABLE_TEXT_LENGTH }
              },
              people_present: {
                type: "boolean", description: PEOPLE_PRESENT_DESCRIPTION
              }
            },
            required: %w[caption tags readable_text people_present],
            additionalProperties: false
          }
        }
      },
      usage: { include: true },
      provider: {
        zdr: true,
        data_collection: "deny",
        require_parameters: true,
        ignore: ignored_providers.presence
      }.compact
    }
  end

  def prompt_with_context(context)
    context = context.to_h.compact_blank
    return @prompt if context.empty?

    lines = context.map { |key, value| "- #{key.to_s.humanize}: #{value}" }
    <<~PROMPT.strip
      #{@prompt}

      Known photo metadata:
      #{lines.join("\n")}

      Use this metadata only as supporting context when it helps describe visible content. Do not repeat metadata mechanically, and do not let it override the image.
      Approximate location comes from a broad photo grouping cell. Never identify a building, venue, business, or landmark from location metadata; identify it only when visible evidence supports it.
    PROMPT
  end

  def perform_request(payload)
    request = Net::HTTP::Post.new(ENDPOINT)
    request["Authorization"] = "Bearer #{@api_key}"
    request["Content-Type"] = "application/json"
    request["HTTP-Referer"] = ENV.fetch("PHOTOS_ORIGIN", "https://#{ENV.fetch('PHOTOS_HOST', 'photos.wjr.us')}")
    request["X-Title"] = "wjr photos"
    request.body = JSON.generate(payload)

    Net::HTTP.start(
      ENDPOINT.host,
      ENDPOINT.port,
      use_ssl: true,
      open_timeout: @open_timeout,
      read_timeout: @read_timeout
    ) { |http| http.request(request) }
  rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::ECONNREFUSED, SocketError => error
    raise RetryableError, "OpenRouter request failed: #{error.message}"
  end

  def parse_response(response)
    body = JSON.parse(response.body)
    return body if response.is_a?(Net::HTTPSuccess)

    message = body.dig("error", "message").presence || response.message
    if response.code.to_i == 429 || response.code.to_i >= 500
      raise RetryableError.new(
        "OpenRouter returned HTTP #{response.code}: #{message}",
        retry_after: retry_after_seconds(response),
        details: response_diagnostics(body)
      )
    end

    raise Error, "OpenRouter returned HTTP #{response.code}: #{message}"
  rescue JSON::ParserError => error
    error_class = response.code.to_i >= 500 ? RetryableError : Error
    raise error_class, "OpenRouter returned invalid JSON (HTTP #{response.code}): #{error.message}"
  end

  def parse_content(content, diagnostics: {}, allow_caption_recovery: false)
    return content.stringify_keys if content.is_a?(Hash)

    text = content_text(content)
    if text.blank?
      details = diagnostics.merge("failure_kind" => "empty_content")
      raise RetryableError.new(
        "OpenRouter returned empty vision content (#{diagnostic_label(details)})",
        details:
      )
    end

    text = text.sub(/\A```(?:json)?\s*/i, "").sub(/\s*```\z/, "")
    JSON.parse(text)
  rescue JSON::ParserError => error
    if allow_caption_recovery && (caption = recover_caption(text))
      return {
        "caption" => caption,
        "tags" => [],
        "readable_text" => [],
        "_recovered_from_invalid_json" => true
      }
    end

    details = diagnostics.merge(
      "failure_kind" => "invalid_json",
      "content_preview" => text.to_s.first(500)
    )
    raise RetryableError.new(
      "OpenRouter vision response was not valid JSON: #{error.message} (#{diagnostic_label(details)})",
      details:
    )
  end

  def recover_caption(text)
    match = text.to_s.match(/"caption"\s*:\s*/)
    return unless match

    start = match.end(0)
    return unless text.getbyte(start) == 34

    escaped = false
    index = start + 1
    while index < text.bytesize
      byte = text.getbyte(index)
      if escaped
        escaped = false
      elsif byte == 92
        escaped = true
      elsif byte == 34
        caption = JSON.parse(text.byteslice(start, index - start + 1)).to_s.strip
        return caption.first(MAX_CAPTION_LENGTH).presence
      end
      index += 1
    end

    nil
  rescue JSON::ParserError
    nil
  end

  def content_text(content)
    if content.is_a?(Array)
      content.filter_map { |part| part["text"] if part.is_a?(Hash) }.join
    else
      content.to_s
    end
  end

  def response_diagnostics(body, content: nil)
    choice = body.dig("choices", 0).to_h
    usage = body.fetch("usage", {}).to_h.slice("prompt_tokens", "completion_tokens", "total_tokens", "cost")
    {
      "request_id" => body["id"],
      "model" => body["model"],
      "provider" => body["provider"],
      "finish_reason" => choice["finish_reason"],
      "native_finish_reason" => choice["native_finish_reason"],
      "response_error" => choice["error"] || body["error"],
      "usage" => usage.presence,
      "content_type" => content.class.name,
      "content_bytes" => content_text(content).bytesize
    }.compact
  end

  def diagnostic_label(details)
    [
      "provider=#{details['provider'].presence || 'unknown'}",
      "request=#{details['request_id'].presence || 'unknown'}",
      "finish=#{details['finish_reason'].presence || 'unknown'}",
      "bytes=#{details['content_bytes'] || 0}"
    ].join(" ")
  end

  def retry_after_seconds(response)
    value = response["Retry-After"].to_s.strip
    return if value.blank?

    seconds = Integer(value, exception: false)
    return seconds if seconds&.positive?

    parsed_at = Time.httpdate(value)
    [ (parsed_at - Time.now).ceil, 1 ].max
  rescue ArgumentError
    nil
  end
end
