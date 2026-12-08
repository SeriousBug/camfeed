# Camfeed

Your iPhone camera, as a normal camera in any Mac app.

A menu bar app captures the iPhone Continuity Camera and a CoreMediaIO camera extension publishes it as **Camfeed Camera**. No scenes, no encoder, no audio.

## Install

1. Download `Camfeed.dmg` from [Releases](../../releases/latest) and drag Camfeed to `/Applications`.
2. Open Camfeed and grant camera access.
3. Approve the camera extension in System Settings › General › Login Items & Extensions › Camera Extensions.
4. In any app, pick **Camfeed Camera**.

Requires macOS 14 or later.

Click the menu bar icon to see what the camera sees, pick an iPhone camera or check the extension. The iPhone is only connected while something is watching: an app using the camera, or that preview. When nothing is watching, Camfeed shows its own idle frame. If a preview stays on that frame while an app is using the camera, right-click the menu bar icon and choose **Restart Camfeed**.

## Development

See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md). MIT licensed, see [LICENSE](LICENSE).
