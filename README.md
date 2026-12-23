# jamjamjam

A native January 2027 audio journal for Apple Silicon Macs running macOS 15 or later. Blood 0.0.19 draws the interface and manages the transport. An Objective-C bridge uses AVFoundation for microphone capture and playback.

The interface follows the look of [TOTEMui](https://totem.iltim.as), redrawn in Blood. Its font, Departure Mono by Helena Zhang, is bundled from `fonts/` with its licence.

The controls sit in a deck above the timeline: **XPORT** plays and records, **INPUT** picks the microphone and shows its level, **MODE** switches snapping and looping, **VIEW** zooms, and **CLIP** acts on the selected clip.

## Build and launch

Install Blood and Xcode Command Line Tools, then run:

```sh
./build.sh
open jamjamjam.app
```

Launch the bundle so macOS sees the microphone permission description. Allow microphone access on your first recording. Headphones help keep earlier takes out of the mic.

## Record a day

1. Choose a date. Dates with recordings have a lighter tile.
2. Click or drag an empty part of the timeline to set the playhead. Press **R** to record alongside the existing layers. Press **R** again to finish and return to the take's starting point. Each take gets its own layer.
3. Press **Space** to play or pause. Use **Home** or the rewind button to return to zero.

### Day status

Each date on the calendar carries an icon: **Upcoming**, **Current**, **In progress**, **Done** or **Past due**. To change it, select the day and click the status at the top right.

Until you choose one, the status is automatic: today is Current, earlier days are Past due, and later days are Upcoming, or In progress once they have recordings. A status you choose stays until you change it. Pick **Automatic** to follow the date again. Status changes are not part of undo.

### Choose an input

- Click the name in the **INPUT** panel to pick what to record from. The choice applies to every day and is remembered between launches.
- **System default** follows the input chosen in macOS Sound settings.
- The **LEVEL** bar shows the level while recording. It turns red when the signal clips.
- If the chosen input is not connected, recording waits until you reconnect it or pick another. If it disconnects during a take, the take stops and what was recorded is kept.

## Arrange

- Drag a clip sideways to change when it plays, or up and down to change its layer. A layer can hold several clips. Drop on **New layer** to add one.
- Drag a sample from the sidebar onto the timeline, or use **+** to place it at the playhead on a new layer.
- Clips snap to the grid, the playhead and each other's edges. Hold **⌘** while dragging to place freely, or turn off **Snap**.
- With a clip selected: **←** / **→** nudge, **⌘D** duplicates, **Delete** removes it (the sample stays in the sidebar), **M** mutes its layer.
- **⌘Z** undoes changes made since you opened the day.
- **⌘** scroll zooms, sideways scroll pans, and **Fit** shows the whole day.

A clip dropped on a muted layer is muted too.

## Loop

- Drag in the strip above the ruler to draw a loop region. Drag its ends to resize it or its middle to move it. The same snapping applies.
- **L**, the **Loop** button or a click on the region turns looping on and off. With no region yet, it loops the selected clip or the whole day.
- **Shift L** puts the loop around the selected clip.
- Playback from before the region runs into it, then repeats. Playback from after it jumps to its start.
- Recording ignores the loop and runs straight through.

Each day remembers its own loop.

## Export

Click **EXPORT** beside the day's status, or press **⌘E**, to save the selected day as one WAV file (mono, 44.1 kHz, 24-bit). It contains every unmuted clip as arranged, from 0:00 to the end of the last one. The loop region is ignored. If the layers add up to more than full volume, the whole mix is turned down to avoid distortion.

## Files

Each day saves mono WAV files and a session.plist under `~/Music/jamjamjam/2027-01-DD/`. Keep these together. Click **FILES** in the Samples panel to open the selected day. Set `JAM_SESSIONS` to an absolute directory to use a separate library for testing.

Run `blood test`, `blood check`, and `blood lint main.blood view.blood jam_tests.blood` for local checks.
