# Scrobbling Apple Music plays to Younithm

Younithm takes ListenBrainz-format scrobbles. Each play is one POST.

## Request

```
POST <younithm-url>/1/submit-listens
Authorization: Token <token>
Content-Type: application/json
```

```json
{
  "listen_type": "single",
  "payload": [{
    "listened_at": 1764000000,
    "track_metadata": {
      "artist_name": "Artist A & Artist B",
      "track_name": "Song",
      "release_name": "Album - Single",
      "additional_info": {
        "origin_url": "https://music.apple.com/us/album/album-single/123?i=456",
        "isrc": "USRC12345678",
        "duration_ms": 213000,
        "music_service": "music.apple.com",
        "submission_client": "my-apple-scrobbler",
        "submission_client_version": "1.0"
      }
    }
  }]
}
```

Success is `200 {"status":"ok","accepted":1,"duplicates":0}`. A `401` means the token is wrong.

## Fields

| Field | Source (MusicKit catalog song) | Notes |
|---|---|---|
| `listened_at` | when the play started | Integer Unix seconds |
| `artist_name` | `artistName` | Required. Send as is; don't split "A & B" |
| `track_name` | `name` | Required |
| `release_name` | `albumName` | Send as is; don't strip " - Single" / " - EP" |
| `origin_url` | `url` | **Most important.** Younithm reads the album id from `/album/<name>/<id>` and the song id from `?i=<id>`. Use the album URL form so both are present |
| `isrc` | `isrc` | Fallback key |
| `duration_ms` | `durationInMillis` | Integer |
| `music_service` | always `"music.apple.com"` | |
| `submission_client` | your app's name | Shown as the scrobble's source. Put the version in `submission_client_version`, not here |

Leave a key out when you have no value. Don't send empty strings.

## Rules

- **Catalog ids only.** Library ids (Music.app persistent IDs, `i.xxxx` library-song ids) are useless to Younithm. For a library song, take `playParams.catalogId` and fetch `GET /v1/catalog/{storefront}/songs/{catalogId}` for `url` and `isrc`. With no catalog match, send names and duration only.
- **No other ids needed.** Younithm ignores Apple artist ids, UPCs and other extra keys today. It fetches those from Apple itself once it has the song and album ids.
- **One play, one scrobble.** Apple's recently-played history has no timestamps, so record when you first saw each play and never send the same play twice. Younithm drops a scrobble as a duplicate only when the same artist and title already exist within a few seconds of `listened_at` (2 s by default), so a re-sent play with a different estimated time counts as a new play.
- **Backlog:** use `"listen_type": "import"` with up to 1000 listens in `payload`.
- **Now playing (optional):** same body with `"listen_type": "playing_now"`, exactly one listen, and **no** `listened_at`.
