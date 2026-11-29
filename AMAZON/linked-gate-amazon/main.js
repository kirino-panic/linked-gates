// ListenBrainz-compatible scrobbling for Apple Music. Playback is tracked per queue entry and by end-to-start
// position wraps, so consecutive copies of a song and repeat-one are separate listens. Failed completed listens stay
// in Ampify storage and are retried in order.

const VERSION = "1.0.0";
const CLIENT = "Linked Gate AMAZON";
const WEB_PLAYER = "https://music.apple.com";
const WEB_PLAYER_PAGE = WEB_PLAYER + "/us/browse";
const CATALOG = "https://amp-api.music.apple.com/v1/catalog/";
const MAX_PENDING = 500;
const MAX_METADATA = 200;
const TOKEN_LIFETIME_MS = 5 * 24 * 3600 * 1000;
const RETRY_MS = 5 * 60 * 1000;
const OBSERVE_MS = 5000;

const setting = (key, fallback) => Ampify.config.get(key, fallback);
const DEFAULT_SERVER = "";
const SERVER_HOST = /^https:\/\/([^/]+)/.exec(DEFAULT_SERVER)?.[1].toLowerCase() ?? "";
const PENDING_KEY = "pending." + Ampify.crypto.md5(DEFAULT_SERVER);
const SETTINGS_PAGE = "/linked-gate";
const TOKEN_ACCEPTED = "Connection successful. The server accepted the token.";
const playbackOptions = [
  { key: "now-playing", label: "Send now playing data", fallback: true },
  { key: "additional-metadata", label: "Send Younithm-specific metadata", fallback: true,
    tooltip: "Sends additional metadata to Younithm to improve matching." },
  { key: "scrobble-percent", label: "Scrobbling threshold (percentage)", fallback: 50, min: 1, max: 100 },
  { key: "scrobble-after", label: "Scrobbling threshold (seconds)", fallback: 240, min: 1, max: 3600 },
  { key: "minimum-length", label: "Minimum track length (seconds)", fallback: 30, min: 0, max: 600 },
];
const playback = Object.fromEntries(playbackOptions.map(({ key, fallback }) => [key, setting(key, fallback)]));

function submissionUrl(value) {
  const match = /^https:\/\/([a-zA-Z0-9.-]+)(?:\/[^?#\s\\]*)?$/.exec(value);
  if (!match || match[1].toLowerCase() !== SERVER_HOST || /[\u0000-\u001f\u007f]/.test(value)) return "";
  const base = value.replace(/\/+$/, "");
  if (base.endsWith("/submit-listens")) return base;
  return base.endsWith("/1") ? base + "/submit-listens" : base + "/1/submit-listens";
}

function connection() {
  try {
    const saved = JSON.parse(setting("connection-token", "null"));
    if (saved?.setupUrl === DEFAULT_SERVER && typeof saved.url === "string" &&
        submissionUrl(saved.url) && typeof saved.token === "string") {
      return { url: saved.url, token: saved.token };
    }
  } catch {
    // Ignore a malformed local settings value.
  }
  return { url: DEFAULT_SERVER, token: "" };
}

const validToken = (token) => /^[\x21-\x7e]{1,160}$/.test(token);
const authorization = (token) => ({ Authorization: "Token " + token, Accept: "application/json" });
const connectionError = (url, token) => {
  if (!SERVER_HOST) return "Run setup.ps1 to configure your server.";
  if (!submissionUrl(url)) return "Enter an HTTPS URL on " + SERVER_HOST + ".";
  if (!validToken(token)) return "Enter your token.";
  return "";
};

async function testConnection(url, token) {
  const problem = connectionError(url, token);
  if (problem) return problem;
  const validateUrl = submissionUrl(url).replace(/\/submit-listens$/, "/validate-token");
  let answer;
  try {
    answer = await Ampify.http.get(validateUrl, { headers: authorization(token) });
  } catch {
    return "Could not reach the server.";
  }
  const result = parsed(answer);
  if (answer.status === 401 || answer.status === 403 || (answer.status === 200 && result?.valid === false)) {
    return "The server rejected the token.";
  }
  if (answer.status === 200 && result?.valid === true) return TOKEN_ACCEPTED;
  if (!answer.status) return "Could not reach the server.";
  if (answer.status === 404 || answer.status === 405 || answer.status === 200) {
    return "The server did not return a token validation result.";
  }
  return "Token validation failed (HTTP " + answer.status + ").";
}

let pageRevision = 0;

function openSettingsPage() {
  const revision = ++pageRevision;
  let saved = connection();
  let url = saved.url;
  let token = "";
  let editing = false;
  let testing = false;
  let status = saved.token ? "Checking connection…" : "Not connected";
  let connected = false;
  let connectionMessage = "";
  let playbackMessage = "";
  let request = 0;
  const draft = { ...playback };
  const effectiveToken = () => token.trim() || saved.token;

  function show() {
    if (revision !== pageRevision) return;
    const editor = editing ? [
        { type: "text", text: SERVER_HOST ? "This installation can connect to " + SERVER_HOST + "." :
          "Run setup.ps1 to configure your server.", wrap: true },
        { type: "textfield", label: "Server URL", value: url, disabled: testing,
          onChange: (event) => { url = event.value; } },
        { type: "textfield", label: "User token",
          placeholder: saved.token ? "Leave blank to keep saved token" : "Paste your token",
          value: token, disabled: testing, onChange: (event) => { token = event.value; } },
        { type: "row", gap: 8, children: [
          { type: "button", label: "Test connection", disabled: testing, onClick: runTest },
          { type: "button", label: "Save connection", disabled: testing, onClick: save },
        ] },
    ] : [];
    Ampify.ui.page.register(SETTINGS_PAGE, {
      type: "stack", gap: 12, padding: 20, children: [
        { type: "text", text: "Connection", size: 20 },
        { type: "row", gap: 16, children: [
          { type: "text", text: status, wrap: true, grow: true },
          ...(!editing ? [{ type: "button", label: connected ? "Edit" : "Set up", onClick: () => {
            editing = true;
            connectionMessage = "";
            show();
          } }] : []),
        ] },
        ...editor,
        ...(connectionMessage ? [{ type: "text", text: connectionMessage, wrap: true }] : []),
        { type: "divider" },
        { type: "text", text: "Scrobbling", size: 20 },
        ...playbackOptions.map(({ key, label, fallback, min, max, tooltip }) => ({
          type: typeof fallback === "boolean" ? "toggle" : "slider",
          label, tooltip, checked: draft[key], value: draft[key], min, max, step: 1,
          onChange: (event) => { draft[key] = event.value; },
        })),
        { type: "button", label: "Save scrobbling settings", onClick: savePlayback },
        ...(playbackMessage ? [{ type: "text", text: playbackMessage }] : []),
      ],
    });
  }

  async function checkSaved() {
    if (!saved.token) return;
    const id = ++request;
    const result = await testConnection(saved.url, saved.token);
    if (id !== request || revision !== pageRevision) return;
    connected = result === TOKEN_ACCEPTED;
    status = connected ? "Connected to " + saved.url : "Not connected";
    if (!editing && !connected) connectionMessage = result;
    // Keep the form mounted while the user is typing.
    if (!editing) show();
  }

  async function runTest() {
    if (testing) return;
    testing = true;
    connectionMessage = "Checking token…";
    show();
    const result = await testConnection(url.trim(), effectiveToken());
    testing = false;
    connectionMessage = result;
    show();
  }

  function save() {
    const address = url.trim();
    const credential = effectiveToken();
    const problem = connectionError(address, credential);
    if (problem) {
      connectionMessage = problem;
      show();
      return;
    }
    if (address !== saved.url || credential !== saved.token) {
      Ampify.config.set("connection-token", JSON.stringify({ setupUrl: DEFAULT_SERVER, url: address, token: credential }));
    }
    saved = { url: address, token: credential };
    token = "";
    editing = false;
    connected = false;
    status = "Checking connection…";
    connectionMessage = "Connection settings saved.";
    show();
    checkSaved();
    if (current) maybeNowPlaying(current);
    flush();
  }

  function savePlayback() {
    for (const { key, fallback, min, max } of playbackOptions) {
      const value = draft[key];
      if (typeof fallback === "number" && (!Number.isFinite(value) || value < min || value > max)) return;
      if (value === playback[key]) continue;
      Ampify.config.set(key, value);
      playback[key] = value;
    }
    playbackMessage = "Scrobbling settings saved.";
    show();
  }

  show();
  Ampify.ui.navigate(SETTINGS_PAGE);
  checkSaved();
}

function country() {
  const match = /[-_]([A-Za-z]{2})$/.exec(String(Ampify.locale || ""));
  return match ? match[1].toLowerCase() : "us";
}

function parsed(answer) {
  try { return JSON.parse(answer.text); } catch { return null; }
}

// Apple's public web-player token. It is not an account token and carries no user identity.
function webToken() {
  const kept = Ampify.storage.get("appleWebToken", null);
  if (kept && kept.token && Date.now() < kept.until) return Promise.resolve(kept.token);
  return Ampify.http.get(WEB_PLAYER_PAGE)
    .then((page) => {
      const path = page.status === 200 ? (/\/assets\/index[~\w.-]*\.js/.exec(page.text) || [])[0] : "";
      return path ? Ampify.http.get(WEB_PLAYER + path) : { status: 0, text: "" };
    })
    .then((script) => {
      const token = script.status === 200 ? (/eyJ[\w-]+\.eyJ[\w-]+\.[\w-]+/.exec(script.text) || [])[0] : "";
      if (!token) throw new Error("Apple Music's web token was unavailable");
      Ampify.storage.set("appleWebToken", { token, until: Date.now() + TOKEN_LIFETIME_MS });
      return token;
    });
}

const METADATA_KEY = "catalogMetadata.3";
const metadataCache = new Map(Object.entries(Ampify.storage.get(METADATA_KEY, {})));

function rememberMetadata(id, value) {
  metadataCache.delete(id);
  metadataCache.set(id, value);
  while (metadataCache.size > MAX_METADATA) metadataCache.delete(metadataCache.keys().next().value);
  Ampify.storage.set(METADATA_KEY, Object.fromEntries(metadataCache));
}

const nonempty = (value) => typeof value === "string" && value.trim() ? value : undefined;
const identifier = (value) => typeof value === "string" && /^[1-9]\d*$/.test(value) ? value : undefined;
const duration = (value) => Number.isSafeInteger(value) && value > 0 ? value : undefined;
const normalized = (value) => String(value || "").normalize("NFKC").toLowerCase()
  .replace(/[^\p{L}\p{N}\p{M}]+/gu, " ").trim();

function currentCatalogId(track) {
  const direct = identifier(track.catalogId);
  if (direct) return direct;
  try {
    const items = Ampify.player.queue?.list()?.items || [];
    const item = items.find((entry) => entry?.section === "current");
    if (!item || normalized(item.title) !== normalized(track.title)) return undefined;
    if (track.queueItemId && item.id) {
      return String(item.id) === String(track.queueItemId) ? identifier(item.catalogId) : undefined;
    }
    if (normalized(item.artist) === normalized(track.artist) && normalized(item.album) === normalized(track.album) &&
        normalized(track.artist) && normalized(track.album)) return identifier(item.catalogId);
  } catch {
    // The queue may be unavailable while Apple Music is opening.
  }
  return undefined;
}

async function searchCatalogId(track, durationMs, storefront, token) {
  const title = normalized(track.title);
  const artist = normalized(track.artist);
  const album = normalized(track.album);
  if (!title || !artist || !album) return undefined;
  const term = encodeURIComponent(track.title + " " + track.artist);
  const body = await catalogRequest(storefront + "/search?types=songs&limit=25&term=" + term, token);
  const songs = body?.results?.songs?.data;
  if (!Array.isArray(songs)) return undefined;
  const matches = new Set();
  for (const song of songs) {
    const id = identifier(song.id);
    const attributes = song.attributes;
    if (!id || !attributes || normalized(attributes.name) !== title ||
        normalized(attributes.artistName) !== artist || normalized(attributes.albumName) !== album) continue;
    if (durationMs > 0 && duration(attributes.durationInMillis) &&
        Math.abs(attributes.durationInMillis - durationMs) > 5000) continue;
    matches.add(id);
  }
  return matches.size === 1 ? matches.values().next().value : undefined;
}

function artistCredits(resource, included = []) {
  const artists = resource?.relationships?.artists?.data;
  if (!Array.isArray(artists) || !artists.length) return undefined;
  const credits = [];
  for (const artist of artists) {
    const name = nonempty(artist?.attributes?.name) ??
      nonempty(included.find((entry) => entry.type === "artists" && entry.id === artist?.id)?.attributes?.name);
    if (!name) return undefined;
    credits.push({ name, apple_id: identifier(artist.id) });
  }
  return credits;
}

async function catalogRequest(path, token) {
  const answer = await Ampify.http.get(CATALOG + path, { headers: { Authorization: "Bearer " + token, Origin: WEB_PLAYER } });
  if (answer.status === 401 || answer.status === 403) Ampify.storage.remove("appleWebToken");
  if (answer.status !== 200) throw new Error("Apple catalog HTTP " + answer.status);
  return parsed(answer);
}

async function getCatalogResource(storefront, type, id, token) {
  const include = type === "songs" ? "artists,albums" : "artists";
  const body = await catalogRequest(storefront + "/" + type + "/" + id + "?include=" + include, token);
  const resource = Array.isArray(body?.data) && body.data.find((entry) => entry.id === id && entry.type === type);
  if (!resource) throw new Error("Apple returned no matching " + type + " resource");
  return { resource, included: body.included };
}

async function catalogMetadata(track, durationMs) {
  const storefront = country();
  const directId = currentCatalogId(track);
  const key = directId ? storefront + "/song/" + directId :
    JSON.stringify([storefront, normalized(track.title), normalized(track.artist), normalized(track.album), durationMs]);
  const cached = metadataCache.get(key);
  if (cached?.expires > Date.now()) return cached.value;
  try {
    const token = await webToken();
    const catalogId = directId || await searchCatalogId(track, durationMs, storefront, token);
    if (!catalogId) {
      rememberMetadata(key, { value: {}, expires: Date.now() + 120000 });
      return {};
    }
    const { resource: song, included } = await getCatalogResource(storefront, "songs", catalogId, token);
    const attributes = song.attributes ?? {};
    const url = /^https:\/\/music\.apple\.com\/[a-z]{2}\/album\/[^/?#]+\/([1-9]\d*)\?([^#]+)(?:#.*)?$/.exec(attributes.url);
    const originUrl = url && url[2].split("&").includes("i=" + catalogId) ? url[0] : undefined;
    const albumId = originUrl ? url[1] : identifier(song.relationships?.albums?.data?.[0]?.id);
    const value = {
      title: nonempty(attributes.name),
      artist: nonempty(attributes.artistName),
      album: nonempty(attributes.albumName),
      durationMs: duration(attributes.durationInMillis),
      artistCredits: artistCredits(song, included),
      url: originUrl,
      isrc: nonempty(attributes.isrc),
    };
    if (albumId) {
      try {
        const album = await getCatalogResource(storefront, "albums", albumId, token);
        value.releaseArtistCredits = artistCredits(album.resource, album.included);
        value.releaseArtist = nonempty(album.resource.attributes?.artistName);
        if (!value.url) {
          const albumAddress = /^https:\/\/music\.apple\.com\/[a-z]{2}\/album\/[^/?#]+\/([1-9]\d*)$/
            .exec(album.resource.attributes?.url);
          if (albumAddress?.[1] === albumId) value.url = albumAddress[0] + "?i=" + catalogId;
        }
      } catch (error) {
        Ampify.log("ListenBrainz: album credits unavailable (" + error.message + ")");
        return value;
      }
    }
    rememberMetadata(key, { value, expires: Date.now() + TOKEN_LIFETIME_MS });
    return value;
  } catch (error) {
    Ampify.log("ListenBrainz: catalog metadata unavailable (" + error.message + ")");
    return {};
  }
}

function trackMetadata(instance, extra) {
  const track = instance.track;
  const artist = extra.artist ?? nonempty(track.artist);
  const title = extra.title ?? nonempty(track.title);
  if (!artist || !title) return undefined;
  const releaseArtists = extra.releaseArtistCredits?.map((credit) => credit.name);
  return {
    artist_name: artist,
    track_name: title,
    release_name: extra.album ?? nonempty(track.album),
    additional_info: {
      origin_url: extra.url,
      isrc: extra.isrc,
      duration_ms: extra.durationMs ?? duration(Math.round(instance.durationMs)),
      music_service: "music.apple.com",
      submission_client: CLIENT,
      submission_client_version: VERSION,
      artist_names: extra.artistCredits?.map((credit) => credit.name),
      artist_credits: extra.artistCredits,
      release_artist_credits: extra.releaseArtistCredits,
      release_artist_name: extra.releaseArtist ?? releaseArtists?.join(", "),
      release_artist_names: releaseArtists,
    },
  };
}

function post(document) {
  const { url, token } = connection();
  if (connectionError(url, token)) return Promise.resolve(false);
  const endpoint = submissionUrl(url);
  const submission = playback["additional-metadata"] ? document : {
    ...document,
    payload: document.payload.map((listen) => {
      const info = { ...listen.track_metadata.additional_info };
      delete info.artist_credits;
      delete info.release_artist_credits;
      return { ...listen, track_metadata: { ...listen.track_metadata, additional_info: info } };
    }),
  };
  return Ampify.http.post(endpoint, JSON.stringify(submission), {
    headers: { ...authorization(token), "Content-Type": "application/json" },
  }).then((answer) => {
    if (answer.status >= 200 && answer.status < 300) return true;
    Ampify.log("ListenBrainz: server rejected " + document.listen_type + " (HTTP " + answer.status + ")");
    return false;
  }).catch((error) => {
    Ampify.log("ListenBrainz: " + document.listen_type + " was not sent (" + error.message + ")");
    return false;
  });
}

let historyInFlight = null;
let freshHistoryQueue = Promise.resolve();

function flush(freshListen) {
  const { url, token } = connection();
  if (historyInFlight) return historyInFlight;
  if (connectionError(url, token)) return;
  const pending = Ampify.storage.get(PENDING_KEY, []);
  if (!pending.length) return;
  // Keep fresh plays ahead of older retries and select the specific play that reached its threshold.
  const listen = freshListen
    ? pending.find((entry) => JSON.stringify(entry) === JSON.stringify(freshListen))
    : pending[0];
  if (!listen) return;
  if (listen.listened_at === undefined) {
    listen.listened_at = Math.floor(Date.now() / 1000);
    // Persist the timestamp before sending so even a retry after a restart represents the same listen.
    Ampify.storage.set(PENDING_KEY, pending);
  }
  historyInFlight = post({ listen_type: freshListen ? "single" : "import", payload: [listen] }).then((accepted) => {
    if (accepted) {
      const rest = Ampify.storage.get(PENDING_KEY, []);
      const index = rest.findIndex((entry) => JSON.stringify(entry) === JSON.stringify(listen));
      if (index >= 0) rest.splice(index, 1);
      Ampify.storage.set(PENDING_KEY, rest);
    }
  }).finally(() => {
    historyInFlight = null;
  });
  return historyInFlight;
}

async function submitQualifiedPlay(instance) {
  if (!SERVER_HOST) return;
  const metadata = trackMetadata(instance, await instance.metadata);
  if (!metadata) return;
  const pending = Ampify.storage.get(PENDING_KEY, []);
  const listen = { track_metadata: metadata };
  pending.push(listen);
  while (pending.length > MAX_PENDING) pending.shift();
  Ampify.storage.set(PENDING_KEY, pending);
  // Start the history request once the metadata is ready. It has no dependency on Now Playing.
  // If another history submission is active, let it finish before sending this queued play.
  const send = freshHistoryQueue.then(async () => {
    while (historyInFlight) await historyInFlight;
    await flush(listen);
  });
  freshHistoryQueue = send.catch(() => {});
  await send;
}

let serial = 0;
let current = null;

function identity(track) {
  return track.queueItemId ? "queue:" + track.queueItemId
    : "track:" + (track.catalogId || track.id || track.title + "\n" + track.artist + "\n" + track.album);
}

function threshold(instance) {
  return Math.min(instance.durationMs * playback["scrobble-percent"] / 100, playback["scrobble-after"] * 1000);
}

function checkThreshold(instance) {
  if (instance.done || instance.durationMs <= playback["minimum-length"] * 1000 ||
      instance.playedMs < threshold(instance)) return;
  instance.done = true;
  submitQualifiedPlay(instance).catch((error) => Ampify.log("ListenBrainz: could not queue the play (" + error.message + ")"));
}

function accrue(instance, state, now) {
  const wall = Math.max(0, now - instance.lastAt);
  const position = Math.max(0, Number(state.positionMs) || 0);
  const moved = position - instance.lastPosition;
  // Count wall time only when the playback position advanced plausibly. This excludes pauses, stalls and forward seeks.
  if (instance.playing && moved > 0 && moved <= wall * 4 + 5000) instance.playedMs += wall;
  instance.lastAt = now;
  instance.lastPosition = position;
  instance.playing = !!state.playing;
  if (state.durationMs > 0) instance.durationMs = state.durationMs;
  checkThreshold(instance);
}

function begin(state, now) {
  const track = state.track;
  const position = Math.max(0, Number(state.positionMs) || 0);
  const instance = {
    serial: ++serial,
    key: identity(track),
    track: { ...track },
    durationMs: Math.max(0, Number(state.durationMs) || 0),
    playedMs: 0,
    lastAt: now,
    lastPosition: position,
    playing: !!state.playing,
    done: false,
    nowPlayingScheduled: false,
    metadata: SERVER_HOST ? catalogMetadata(track, state.durationMs) : Promise.resolve({}),
  };
  current = instance;
  maybeNowPlaying(instance);
}

function maybeNowPlaying(instance) {
  const { url, token } = connection();
  if (!playback["now-playing"] || !instance.playing || instance.nowPlayingScheduled ||
      connectionError(url, token)) return;
  instance.nowPlayingScheduled = true;
  instance.metadata.then((extra) => {
    if (current?.serial !== instance.serial || !instance.playing || !playback["now-playing"]) {
      instance.nowPlayingScheduled = false;
      return;
    }
    const metadata = trackMetadata(instance, extra);
    if (!metadata) return;
    post({ listen_type: "playing_now", payload: [{ track_metadata: metadata }] });
  });
}

function observe(state, event) {
  const now = Date.now();
  if (!state || !state.track) {
    current = null;
    return;
  }
  const key = identity(state.track);
  const position = Math.max(0, Number(state.positionMs) || 0);
  const wrapped = current && key === current.key && current.durationMs > 0 &&
    current.lastPosition >= current.durationMs - 7000 && position <= 10000;
  const announcedAgain = current && key === current.key && event === "trackchange" && position <= 10000 && current.lastPosition > 10000;
  if (!current || key !== current.key || wrapped || announcedAgain) {
    begin(state, now);
    return;
  }
  accrue(current, state, now);
  maybeNowPlaying(current);
}

Ampify.player.on("trackchange", (state) => observe(state, "trackchange"));
Ampify.player.on("statechange", (state) => observe(state, "statechange"));
Ampify.player.on("progress", (state) => observe(state, "progress"));
Ampify.ui.sidebar.addItem({ label: "Linked Gate Settings", icon: "\uE713", onClick: openSettingsPage });
observe(Ampify.player.state(), "start");
setInterval(() => observe(Ampify.player.state(), "timer"), OBSERVE_MS);
setInterval(flush, RETRY_MS);
flush();
