# PS5DubKit

Own code, written separately. Does NOT contain, copy or import any code from iPlay5, chiaki-ng, Chiaki or P5M.

What it does: takes video frames (`CVPixelBuffer`) from any source, crops a user-set subtitle area,
recognises text (Apple Vision), translates it to Ukrainian (on-device Apple Translation by default,
Google Gemini optional with the user's own key) and speaks it (system voice).

## The whole integration surface (3 calls)

A host app (any Remote Play client, or something else) needs only:

1. `DubbingController.shared.processFrame(pixelBuffer)` for every decoded video frame.
2. Screens: `DubbingRegionEditor(videoAspect:)` over the video, `DubbingControlPanel()` (start/stop + status),
   `DubbingSettingsPage()` (optional Gemini key), `DubbingLanguagePackHost()` (Apple's language-pack download dialog).
3. `DubbingController.shared.stopDubbing()` when the screen closes.

Language: everything is translated INTO the phone's language; the subtitle language is detected automatically.
UI texts: English, or Ukrainian when the phone is Ukrainian.

The module never touches the host's audio session, networking or UI state.

## Why it is a separate package

Keeps this code independent from the licence of whatever client supplies the video, so the video
source can be replaced without rewriting this module.

## Licence

Not decided yet. Choose it deliberately (with a lawyer) before distributing. Distributed together with an
AGPL-3.0 client in one app, the combined app must follow the AGPL terms.
