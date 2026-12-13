// This entry point runs only in the standalone kiosk document.
const player = document.querySelector("[data-manifest-url]")
const stage = player.querySelector(".kiosk-stage")
const status = player.querySelector(".kiosk-status")
const controls = player.querySelector(".kiosk-controls")
const playback = controls.querySelector("[data-playback]")
const fullscreen = controls.querySelector("[data-fullscreen]")
const key = location.hash.slice(1)
const retryDelay = 15_000

let sequence, index = -1
let currentPhotos = []
let interval = 10_000
let paused = false, loading = false, stopped = false
let checkingAccess = false
let advanceTimer, idleTimer, accessTimer
let lastVerified = 0

class AccessDenied extends Error {}
class MissingPhoto extends Error {}

async function request(path, { method = "GET", image = false } = {}) {
  const response = await fetch(path, {
    method,
    mode: "same-origin",
    credentials: "omit",
    redirect: "error",
    cache: "no-store",
    referrerPolicy: "no-referrer",
    headers: { Authorization: `Bearer ${key}` },
    signal: AbortSignal.timeout(30_000)
  })
  if ([401, 403].includes(response.status)) throw new AccessDenied()
  if (response.status === 404 && !image) throw new AccessDenied()
  if (image && !response.ok && response.status !== 429) throw new MissingPhoto()
  if (!response.ok) throw new Error("Slideshow request failed")
  return response
}

function isPortrait(photo) {
  return photo.height > photo.width
}

function hasDimensions(photo) {
  return photo.width > 0 && photo.height > 0
}

function shuffleFrames(frames, start) {
  for (let i = frames.length - 1; i > start; i--) {
    const j = start + Math.floor(Math.random() * (i - start + 1))
    const swap = frames[i]
    frames[i] = frames[j]
    frames[j] = swap
  }
}

function groupNeighbors(portraits) {
  // Keep unmatched portraits together in source order so they don't split a match.
  const matches = new Map()
  for (const field of ["capture_group", "place_group"]) {
    const groups = new Map()
    for (const photo of portraits) {
      const key = photo[field]
      if (!key || matches.has(photo)) continue
      if (!groups.has(key)) groups.set(key, [])
      groups.get(key).push(photo)
    }
    for (const group of groups.values()) {
      if (group.length < 2) continue
      for (const photo of group) matches.set(photo, group[0].order)
    }
  }
  if (!matches.size) return null
  const groupOrder = photo => matches.get(photo) ?? Number.MAX_SAFE_INTEGER
  portraits.sort((a, b) => groupOrder(a) - groupOrder(b))
  return matches
}

function portraitFrames(portraits, shuffled = false) {
  if (portraits.length < 2) return portraits.map(photo => [photo])

  const matches = shuffled ? groupNeighbors(portraits) : null
  const screenRatio = window.innerWidth > 0 && window.innerHeight > 0 ? window.innerWidth / window.innerHeight : 16 / 9
  const cost = Array(portraits.length + 1).fill(Infinity)
  const groupSizes = []
  cost[portraits.length] = 0
  // Work backwards so a good fit now never strands one portrait later.
  for (let start = portraits.length - 2; start >= 0; start--) {
    for (const size of [3, 2]) {
      const end = start + size
      if (!Number.isFinite(cost[end])) continue
      const tileRatio = screenRatio / size
      let frameCost = cost[end]
      for (let i = start; i < end; i++) {
        // A split costs more than all possible cropping combined. Allow it
        // only when needed to avoid stranding a portrait on its own.
        if (matches && i > start && matches.get(portraits[i]) !== matches.get(portraits[i - 1])) {
          frameCost += portraits.length
        }
        const ratio = portraits[i].width / portraits[i].height
        // With object-fit: cover, this is the fraction of the image cropped out.
        frameCost += 1 - Math.min(ratio / tileRatio, tileRatio / ratio)
      }
      // Prefer a trio first when two arrangements crop the same amount.
      if (frameCost < cost[start] - 1e-9) {
        cost[start] = frameCost
        groupSizes[start] = size
      }
    }
  }

  const frames = []
  for (let start = 0; start < portraits.length; start += groupSizes[start]) {
    frames.push(portraits.slice(start, start + groupSizes[start]))
  }
  return frames
}

class FrameSequence {
  constructor(items, shuffled) {
    this.items = items
    this.shuffled = shuffled
    this.frames = []
    this.cursor = 0
    this.portraits = []
    if (!shuffled && items.every(hasDimensions)) {
      const portraits = portraitFrames(items.filter(isPortrait))
      this.frames = [...portraits, ...items.filter(photo => !isPortrait(photo)).map(photo => [photo])]
      this.frames.sort((a, b) => a[0].order - b[0].order)
      this.cursor = items.length
    }
  }

  async at(position, images) {
    if (position < this.frames.length) return this.frames[position]
    const start = this.frames.length
    // Use all available dimensions but decode at most six new photos at a time.
    // That's enough to compare three pairs with two trios before playback.
    while (this.cursor < this.items.length) {
      const photo = this.items[this.cursor]
      if (!hasDimensions(photo)) {
        if (images.size >= 6) break
        try {
          await loadPhoto(photo, images)
        } catch (error) {
          if (error instanceof MissingPhoto) this.cursor++
          throw error
        }
      }
      this.cursor++
      if (isPortrait(photo)) {
        this.portraits.push(photo)
        if (!this.shuffled && this.portraits.length === 6) {
          const [first] = portraitFrames(this.portraits)
          this.frames.push(this.portraits.splice(0, first.length))
        }
      } else {
        this.frames.push([photo])
      }
      if (!this.shuffled && this.frames.length > start) break
    }
    if (this.shuffled || this.cursor === this.items.length) {
      const frames = portraitFrames(this.portraits, this.shuffled)
      // Keep a pair or trio in reserve in case only one more portrait turns up.
      this.portraits = this.cursor < this.items.length ? frames.pop() || [] : []
      for (const frame of frames) this.frames.push(frame)
    }
    if (this.shuffled) shuffleFrames(this.frames, start)
    return this.frames[position]
  }
}

async function refreshSlides() {
  const url = new URL(player.dataset.manifestUrl, location.href)
  const items = []
  let settings
  do {
    const response = await request(url)
    const page = await response.json()
    settings ||= page
    items.push(...page.slides)
    if (page.next_cursor == null) break
    url.searchParams.set("after", page.next_cursor)
  } while (!stopped)
  if (stopped) return

  // Reuse dimensions discovered from the actual rendition on earlier passes.
  const previous = new Map(sequence?.items.map(photo => [photo.id, photo]))
  items.forEach((photo, order) => {
    photo.order = order
    const old = previous.get(photo.id)
    if (!hasDimensions(photo) && old) {
      photo.width = old.width
      photo.height = old.height
    }
  })
  sequence = new FrameSequence(items, settings.shuffle)
  index = -1
  interval = settings.interval_seconds * 1000
  player.style.setProperty("--slide-duration", `${interval}ms`)
  player.classList.toggle("kiosk-motion", settings.ken_burns)
  document.title = settings.name
}

function discardFrame(frame) {
  frame.remove()
  for (const image of frame.querySelectorAll("img")) URL.revokeObjectURL(image.src)
}

function clearStage(message) {
  for (const frame of Array.from(stage.children)) discardFrame(frame)
  currentPhotos = []
  controls.hidden = true
  status.textContent = message
  status.hidden = false
}

function lockPlayer() {
  stopped = true
  clearTimeout(advanceTimer)
  clearInterval(accessTimer)
  document.title = "Photo slideshow"
  clearStage("This slideshow link is unavailable.")
}

async function loadPhoto(photo, images) {
  if (images.has(photo)) return images.get(photo)
  const response = await request(photo.image_url, { image: true })
  const image = new Image()
  image.alt = `Photo ${photo.order + 1} of ${sequence.items.length}`
  image.src = URL.createObjectURL(await response.blob())
  try {
    await image.decode()
  } catch {
    URL.revokeObjectURL(image.src)
    throw new MissingPhoto()
  }
  photo.width = image.naturalWidth
  photo.height = image.naturalHeight
  images.set(photo, image)
  return image
}

function display(photos, images) {
  const previous = stage.querySelector(".kiosk-current")
  const frame = document.createElement("div")
  frame.className = "kiosk-frame"
  for (const photo of photos) {
    const tile = document.createElement("div")
    tile.className = "kiosk-tile"
    // A centered 6% zoom adds 3% on each edge, leaving room for this 2% pan.
    const heading = Math.random() * 2 * Math.PI
    tile.style.setProperty("--kiosk-pan-x", `${(2 * Math.cos(heading)).toFixed(3)}%`)
    tile.style.setProperty("--kiosk-pan-y", `${(2 * Math.sin(heading)).toFixed(3)}%`)
    tile.style.setProperty("--kiosk-zoom-direction", Math.random() < 0.5 ? "alternate" : "alternate-reverse")
    tile.append(images.get(photo))
    frame.append(tile)
    images.delete(photo)
  }
  stage.append(frame)
  // Commit the transparent frame before starting the crossfade.
  frame.getBoundingClientRect()
  frame.classList.add("kiosk-current")
  if (previous) {
    previous.classList.remove("kiosk-current")
    previous.setAttribute("aria-hidden", "true")
    setTimeout(() => discardFrame(previous), 850)
  }
  currentPhotos = photos
  lastVerified = Date.now()
  status.hidden = true
  if (controls.hidden) revealControls()
  controls.hidden = false
}

function scheduleAdvance(delay, retry = false) {
  clearTimeout(advanceTimer)
  if ((!paused || retry) && !stopped) advanceTimer = setTimeout(() => advance(), delay)
}

async function advance(direction = 1) {
  if (stopped || loading) return
  clearTimeout(advanceTimer)
  loading = true
  const wasPaused = paused
  let delay = interval, retry = false
  const images = new Map()
  try {
    if (!sequence) await refreshSlides()
    if (stopped) return
    let position = index + direction
    if (position < 0) position = sequence.frames.length ? sequence.frames.length - 1 : 0
    let photos = await sequence.at(position, images)
    if (!photos && sequence.items.length) {
      await refreshSlides()
      if (stopped) return
      position = 0
      photos = await sequence.at(position, images)
    }
    if (!photos) {
      sequence = null
      clearStage("No photos are available. Checking again…")
      delay = retryDelay
      retry = true
      return
    }

    if (photos.length === currentPhotos.length && photos.every((photo, i) => photo.id === currentPhotos[i].id)) {
      index = position
      delay = interval
      return
    }

    const ready = []
    for (const photo of photos) {
      try {
        await loadPhoto(photo, images)
        ready.push(photo)
      } catch (error) {
        if (!(error instanceof MissingPhoto)) throw error
      }
      if (stopped) return
    }
    if (paused && !wasPaused && currentPhotos.length) return
    index = position
    if (ready.length) {
      display(ready, images)
      delay = interval
    } else {
      if (!stage.childElementCount) clearStage("Waiting for available photos…")
      // Move past a bad derivative without tight-looping over a failed server.
      delay = 3000
      retry = true
    }
  } catch (error) {
    if (error instanceof AccessDenied) return lockPlayer()
    if (!stopped && !stage.childElementCount) clearStage("Waiting for the slideshow to reconnect…")
    delay = retryDelay
    retry = true
  } finally {
    for (const image of images.values()) URL.revokeObjectURL(image.src)
    loading = false
    scheduleAdvance(delay, retry)
  }
}

function togglePlayback() {
  paused = !paused
  playback.textContent = paused ? "Play" : "Pause"
  player.classList.toggle("kiosk-paused", paused)
  scheduleAdvance(interval)
}

function revealControls() {
  player.classList.remove("kiosk-idle")
  clearTimeout(idleTimer)
  idleTimer = setTimeout(() => player.classList.add("kiosk-idle"), 3000)
}

async function checkAccess(force = false) {
  // Paused frames and long display intervals still observe live visibility and
  // revocation. The image endpoint checks both without sending image bytes.
  if (!key || stopped || loading || checkingAccess || (!force && Date.now() - lastVerified < 30_000)) return
  checkingAccess = true
  const photos = currentPhotos
  try {
    if (!photos.length) await request(player.dataset.manifestUrl, { method: "HEAD" })
    for (const photo of photos) await request(photo.image_url, { method: "HEAD", image: true })
    lastVerified = Date.now()
  } catch (error) {
    if (error instanceof AccessDenied) return lockPlayer()
    if (error instanceof MissingPhoto && photos === currentPhotos) {
      clearStage("Refreshing slideshow…")
      if (!loading) {
        sequence = null
        advance()
      }
    }
  } finally {
    checkingAccess = false
  }
}

controls.querySelector("[data-previous]").addEventListener("click", () => advance(-1))
controls.querySelector("[data-next]").addEventListener("click", () => advance())
playback.addEventListener("click", togglePlayback)
fullscreen.hidden = !document.fullscreenEnabled
fullscreen.addEventListener("click", async () => {
  try {
    if (document.fullscreenElement) await document.exitFullscreen()
    else await document.documentElement.requestFullscreen()
  } catch {
    fullscreen.hidden = true
  }
})
document.addEventListener("fullscreenchange", () => {
  fullscreen.textContent = document.fullscreenElement ? "Exit fullscreen" : "Fullscreen"
})
player.addEventListener("pointermove", revealControls)
player.addEventListener("pointerdown", revealControls)
document.addEventListener("keydown", event => {
  revealControls()
  if (controls.hidden || event.altKey || event.ctrlKey || event.metaKey) return
  if (event.key === "ArrowRight") advance()
  else if (event.key === "ArrowLeft") advance(-1)
  else if (event.key === " " && event.target.tagName !== "BUTTON") togglePlayback()
  else return
  event.preventDefault()
})
window.addEventListener("hashchange", () => location.reload())
window.addEventListener("pagehide", lockPlayer)
window.addEventListener("pageshow", event => { if (event.persisted) location.reload() })
document.addEventListener("visibilitychange", () => { if (!document.hidden) checkAccess(true) })

if (key) {
  accessTimer = setInterval(checkAccess, 30_000)
  advance()
} else {
  clearStage("Open the complete kiosk URL, including its key.")
}
