# CodeCues

Native iPhone and iPad programming workspace by Aaron Wade / WadeLightingTools.

CodeCues is for breaking down tracks, placing programming cues, and playing media with configurable LTC timecode and audio routing. It uses an original interface and implementation inspired by the workflow discussed for CuePoints.

**Version 0.6.0 (11).** The app targets iOS and iPadOS 17 and later. Use Xcode 27.1 or later to build with the Duo layout APIs.

## Generator

Use the **Generator ON/OFF** switch in the workspace. It pauses playback and applies the change to the selected track. In **Track & TC**, choose the recorded timecode channel, edit the music start address and frame rate, or set pre-roll. Tap **Save** to apply those settings.

| File selection | Generator | LTC signal |
| --- | --- | --- |
| No Timecode | On | Generate LTC using the track's start timecode and frame rate |
| No Timecode | Off | Silence on every LTC-assigned output |
| TC on Left | Automatically turns Off | Pass through the recorded left channel |
| TC on Right | Automatically turns Off | Pass through the recorded right channel |
| A stripe is selected, then Generator is manually turned On | On | Generate new LTC instead of passing through the stripe |

Selecting a recorded LTC channel excludes that channel from the music mix, even when you turn the generator back on. Selecting **No Timecode** preserves the current generator setting.

On import, CodeCues checks each source channel for consecutive recorded LTC frames. A left-hand stripe is assigned to output 1 and a right-hand stripe to output 2. The generator switches off and the other channel carries the music. For a confirmed 24, 25, or 30 fps non-drop clock, the app also sets the frame rate and calculates the timecode of media frame zero. Review or change the values in **Track & TC** and the jack assignments in **Audio outputs**. Import analysis runs once per new track.

If the recorded clock jumps between sections or its rate is unsupported, the import result flags the clock for review. The LTC output passes through the recorded addresses. The cue list and CSV use a single editable start and frame rate for the whole track. Tapping a cue seeks to its media frame even across a timecode jump.

## Start time and pre-roll

**Music starts at** is the timecode address of media frame zero, independently editable per track.

Pre-roll has exactly four options: **0, 1, 2, or 3 seconds**. Zero disables it. Pre-roll is active only while the generator is on. The remembered choice remains when the generator is switched off.

At **25 fps non-drop**, a music start of **01:00:00:00** with three seconds of pre-roll puts 75 LTC frames before the first music sample.

| Point | Generated timecode | Music |
| --- | --- | --- |
| Transport begins | 00:59:57:00 | Silent |
| Three seconds later | 01:00:00:00 | Media begins |

Start addresses near midnight wrap correctly. Pausing stops music and LTC. Returning to start returns to the beginning of active pre-roll. Frame stepping pauses playback. Turning off the generator preserves pre-roll cues at their original addresses for editing and CSV export. Their seek buttons become available again when generated pre-roll resumes. Move earlier cues before shortening the saved pre-roll interval.

The first implementation supports **24, 25, and 30 fps non-drop**. Fractional rates and drop-frame numbering are not implemented.

## Audio configuration

Each available physical output has one assignment:

- Track Audio Left
- Track Audio Right
- LTC
- Mute

Quick presets provide stereo music, LTC left / audio right, audio left / LTC right, and stereo music plus LTC on channel 3 when enough outputs are connected. Track and LTC gains are independent. Presets change jack assignments. The generator switch keeps its current setting.

On a two-channel connection, one channel of LTC leaves one channel for mono music. Stereo music and a separate LTC feed require at least three outputs.

For a stereo music file, import preserves left and right. If only one side contains signal, it assigns that output and mutes the other. A single-channel music file feeds both outputs in mono. When both source channels contain detected LTC, the initial patch mutes both outputs until you choose the clock and jack.

For a declared LTC stripe, the remaining clean music channel supplies both logical music sides. A one-channel music file feeds both jacks. An output saved with the old Audio Mono assignment displays **Saved mix** and keeps its original sound until you assign it a new signal.

The engine uses the **active iOS audio route** and its reported channel count. It does not reproduce a desktop application's arbitrary three-device selection or macOS Aggregate Devices. Extra interface channels are muted until assigned. A map requiring more channels than the current output blocks playback; it is not silently downmixed.

Active LTC requires a wired route. CodeCues blocks an LTC feed to built-in speakers or wireless outputs. A USB disconnect, an audio interruption, or moving the app into the background pauses playback at the current frame.

After reconnecting an interface, open **Audio outputs** and check its jack assignments. Tap **Play** once to reactivate audio, prepare for the current route if needed, and continue from the paused frame. If iOS still has the audio session reserved for another app or call, wait until it releases the session and tap **Play** again. The wired-output checks also apply when resuming from an interruption.

## Programming workspace

- Native SwiftUI navigation adapts to the available window size.
- Compact layout stacks timeline, cue buttons, and cue list.
- Wider layout places the cue list beside media and timeline.
- A partially open Duo can place the monitor and editing controls on opposite sides of the hinge.
- The full-height playback column sits on the right, beneath the Duo’s system controls. It shows absolute timecode, a vertical seek slider, start, previous and next frame, play/pause, and playback status. Drag down to seek forward. On a fully open iPhone Duo in portrait, the transport runs along the bottom and the waveform has a horizontal seek slider.
- A wide iPad window keeps the track list visible beside the timeline and cues. Narrow windows stack the workspace controls.
- Import one audio or video file per track through Files.
- The music waveform has its own row across the available workspace or fold pane. Zoom up to 128× to inspect a transition. At higher zoom CodeCues reads the visible audio again and draws its positive and negative peaks. Drag the waveform to pan, tap to seek, or use the frame buttons for fine positioning. Selecting a recorded stripe excludes that channel from the waveform and the music mix.
- Mark cues with the five built-in tags or create your own project tags. Use **New Tag** in the workspace, or tap the pencil to open **Edit Tags** and use **+** there. Select an existing tag to edit its name, icon, or color across the project. The CSV Department column uses its current name.
- Tap a cue’s tag or row to seek to its exact frame. Tapping a dot in the waveform’s marker lane also seeks to the cue.
- Swipe right on a cue for **Change Tag** or **Rename Cue**. Rename changes just that cue’s label. Swipe left for **Delete**, which asks for confirmation. Tap the ellipsis to edit cue details.
- Open **Projects** to create a named project, rename one, or switch to another. Import tracks from Files after opening the project they belong to.
- Create a folder in **Projects** to group shows. Each project can belong to one folder. Move a project back to the top level to remove it from a folder. Deleting a folder returns its projects to the top level.
- Swipe right on a project or folder for **Rename** or **Move Project**. Move lets you choose a destination for a project or choose a project to move into a folder. Swipe left for **Delete**. Project swipes also work inside folders.
- Choose **Delete Project** and confirm the project name to remove its tracks and cues from the library. CodeCues also removes its own project-specific media copies on that device. Original recordings in Files, older shared media, and existing iCloud history are retained. With iCloud handoff enabled on devices running build 6 or later, folder changes and project deletions sync between them.
- Save locally after each validated edit.
- Export UTF-8 CSV with proper quoting and spreadsheet-formula protection.
- A fresh installation starts with an empty library. Existing practice projects and their edits remain available after updating.

There are no console command, OSC firing, GO, show-calling, or show-operation features.

## Export timecode ranges for grandMA3

In CodeCues, choose **Export → Export to grandMA3** to save one XML file for the project. The file contains one Timecode pool object with a named group for each CodeCues track. Inside each group, the **Cue points** track holds one passive, one-frame time range per cue at its absolute timecode. The cue label names the range. Its note contains the cue number, tag name and any cue notes.

To test from a USB drive, save the XML in `grandMA3/gma3_library/datapools/timecodes/` on that drive. In grandMA3 onPC, open **Show Creator → Import** and select **Timecodes**. Under **Drive**, select the USB drive and choose the XML file. Under **Local**, choose a free Timecode pool slot as the destination and import. Open each group’s **Cue points** track and check the range positions and notes against the CodeCues project. Native onPC import verification is pending. [grandMA3 import instructions](https://help.malighting.com/grandMA3/2.5/HTML/import-export.html)

## Exchange cue lists with CuePoints

1. In CuePoints on the Mac, choose **File → Export → Spreadsheet**, select the tracks and cue types, choose **Single Cuelist** and **CSV**, and export. To bring recordings along, use **File → Save As Bundle** in an empty folder. The bundle contains a sibling folder named `CP_Media_Bundle`.
2. In CodeCues, open **Projects → Import CuePoints CSV**. Select the CSV, name the new project, and review its tracks. The Generic export omits the frame rate and music start. Enter the timecode of each track’s first media frame, which can precede its first cue. CodeCues also accepts the CuePoints Full Export column names and reads the supplied frame rates.
3. To attach recordings, choose the bundle folder or its `CP_Media_Bundle` folder during review. CodeCues copies unique filename matches into the project. You can import cues with media missing and use **Link Media** on a track later. CodeCues supports 24, 25 and 30 fps non-drop-frame.
4. Tap **Export** in the workspace or track list. Under **CuePoints**, **Current Track CSV** prepares the selected track for the desktop importer, and **Whole Project CSV** includes cues from all tracks. **Folder with Media** saves both forms, the available recordings, and a **Track List.csv** with track order, frame rates, music starts and corresponding filenames. Existing exports keep their own folders.
5. In CuePoints, select the destination track with the same music start and use **File → Import CuePoints From File → To Current Track Comma Separated**. Choose its individual sheet. In **Match Columns**, set the frame rate and review the mappings below. Leave **Rename track on import** off to retain the destination name. **Merge** adds the returned cues alongside the existing ones. **Replace** replaces that track’s cue list.

| CuePoints import field | Generic heading | Full Export heading |
| --- | --- | --- |
| Timecode | Position | Cue Point Position |
| CuePoint type | Type | Marker Type |
| Cue number | Cue No | Cue Point Lighting Cue Number |
| Cue label | Label | Cue Point Label |
| Cue note | Notes | Cue Point Notes |
| Cue fade | Fade | Cue Point Split Fade Time |

The exchange preserves the track names and cue data present in the source CSV, including cue numbering, absolute frame addresses, labels, notes, marker types and supplied fade fields. A CuePoints export can omit tracks with no cue rows. Its native project settings and secondary media references are outside the CSV. CodeCues does not read or write native `.cptsp` projects.

To verify returned cue numbers in CuePoints, reopen the saved project and show the **CUE** and **NOTE** columns. In a two-track test, the reopened project retained cue `11.5` at `01:00:01:03` and cue `12` at `02:00:00:03`, along with their edited labels, notes and marker types. CuePoints’ **Single Cuelist** CSV numbered those same rows `2` and `4` in setlist order. The stored programming cue numbers remained `11.5` and `12`.

In CuePoints 2.0.33, **Save Template** saved marker presets only. The tested template contained no tracks, cues or media.

## Debug reports during testing

Open the workspace’s **…** menu, choose **Settings**, then tap **Save Debug Report**. In Files, select **iCloud Drive → Documents → ChatGPT → CueCode**. The first save creates a JSON file and links it to this installation. Leave **Automatically update report** enabled to update that same file after each group of events. Settings shows the linked filename and the time of the last successful write.

The report contains a timestamped event history across launches and a snapshot of the selected track, timecode, channel assignments, levels, route and transport. Events include media import, waveform analysis, cue edits, playback, seeking, audio interruptions and errors. When iOS provides a crash or hang diagnostic on a later launch, CodeCues records its reporting interval and call stack. Media bytes, project names and cue text stay out of the report.

Sync events identify what triggered a check and how long CodeCues spent discovering projects, applying changes, or preparing media. The elapsed times describe work seen by that device. A report cannot measure how long Apple held a change before notifying the device.

If the destination is temporarily unavailable, CodeCues keeps its on-device event journal. Reopen the app to resume updating the linked file. **Change Folder** reconnects the report if the folder permission changes.

## Pick up a project on another device

Open **Settings → iCloud handoff** and enable **Sync projects with iCloud** on each device. Use the same Apple Account with iCloud Drive enabled. This opt-in sync includes imported media, track settings, cue edits and tags. Each device keeps its own debug-report folder authorization.

Pause on the first device to save your position. Opening CodeCues on the other device starts a refresh when sync is enabled. In **Projects**, select the show you want to work on. CodeCues checks for its latest changes and opens the track paused at the saved frame. Newly downloaded recordings become available for playback after verification. Output routing is checked against the hardware attached to the receiving device.

You can keep editing offline. When iCloud is available, CodeCues merges edits. If both devices changed the same field, open the conflict in Settings to review and choose a value. Allow iCloud time to upload and download large recordings.

## Audio implementation

AudioRenderService decodes the first source audio track and writes a disposable multichannel PCM CAF file containing the music and LTC assignments. Both occupy the **same sample timeline**, including pre-roll. One AVAudioPlayerNode plays that file through AVAudioEngine.

The original C encoder computes LTC from absolute sample position, frame rate, and start address. It does not advance timecode using a UI timer. The UI reads the audio player's rendered sample clock.

Generator, routing, gain, offset, frame-rate, or pre-roll changes pause and rebuild the prepared audio. This version prioritizes explicit synchronized output over instantaneous changes to large files. Preparation uses bounded sample blocks and checks disk space.

Video uses a muted, display-only AVPlayerLayer following the audio transport. It has no independent controls that could unmute the original track or bypass routing. Treat it as reference video; presentation synchronization still needs device verification.

## Open and run on a Mac

1. Open **CueCode.xcodeproj**.
2. Use **Xcode 27.1 or newer with the iOS 27.1 SDK** for Duo's full adaptive display behavior.
3. Select the CueCode scheme and an iPhone Duo simulator.
4. Build and run. Check closed, open, rotated, and resized layouts in Device Hub.
5. For a physical phone, choose your signing team in the app target and select the device.
6. Connect the intended wired audio interface and verify its channel count in Audio outputs.

The deployment target is iOS 17. An older compatible SDK may compile the base app but does not establish full Duo support. No external Swift packages are required.

When adding or removing source files, regenerate the checked-in Xcode project:

~~~sh
python3 scripts/generate_xcode_project.py
~~~

## Verification

Portable C signal tests:

~~~sh
python3 Tests/test_ltc.py
~~~

These compile the actual encoder with warnings treated as errors, then use an independent transition decoder to check its PCM. Coverage includes 24/25/30 fps at 44.1/48 kHz, BCD and sync bits, parity, midnight rollover, arbitrary starts, chunk boundaries, invalid inputs, and a long-timeline sample window.

Swift model tests, on a machine with Swift:

~~~sh
swift test
~~~

Unsigned simulator build:

~~~sh
xcodebuild -project CueCode.xcodeproj -scheme CueCode \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/CueCode-DerivedData CODE_SIGNING_ALLOWED=NO build
~~~

In Xcode, select **CueCode → iPhone Duo**, then choose **Product → Test** to run the iOS integration suite. From the project directory the equivalent command is:

~~~sh
xcodebuild test -project CueCode.xcodeproj -scheme CueCode \
  -destination 'platform=iOS Simulator,name=iPhone Duo'
~~~

The app-hosted tests read rendered PCM at all four pre-roll durations, all three frame rates, and 44.1 and 48 kHz. The 25 fps acceptance test decodes all 100 LTC frames in a four-second export. At 48 kHz, music samples 0 through 143,999 are silent. The first music sample at index 144,000 coincides with frame `01:00:00:00`.

The suite also covers both recorded stripe positions, independent levels, six discrete output channels, waveform isolation, transport, playback of a muted reference video, media import, cue persistence and CSV export. Diagnostics tests exercise ordered events, relaunch recovery, retries and updating a linked JSON file.

The encoder test's independent decoder checked 468 consecutive LTC frames across its six rate combinations. The iOS tests inspect generated files and the simulator transport. Physical interface outputs and receiving-console lock still require the checks below. The optional CI template lives at **CI/cuecode.yml**.

### Hardware acceptance checks

Use the actual iPhone Duo, interface, cabling, and receiving console:

1. Verify output 1/2 left/right mapping and every configured USB output.
2. Test Generator On/Off and recorded LTC on either source channel.
3. Confirm no stripe reaches music, including generator override.
4. Confirm console lock at 24/25/30 fps and the selected start address.
5. Check all four pre-roll choices and midnight crossing.
6. Check play, pause, seek, frame stepping, and end-of-track behavior.
7. Disconnect and reconnect the wired interface, then tap **Play**. Check that playback resumes from the paused frame with the intended music and LTC assignments. Repeat after an audio interruption and verify the transport stays paused until you tap **Play**.
8. Check reference video alignment and adaptive layout across Duo poses.

## Current boundaries

- Work in one project at a time. The project library also works offline. CSV exports the cue sheet for the open project.
- One primary media asset per track; the first audio track is decoded.
- Mono/stereo source audio; unsupported multichannel sources are rejected.
- The cue timeline and generator support 24, 25, and 30 fps non-drop. A file with no confirmed compatible clock needs manual timing review.
- No MTC, Art-Net, external chase or NDI.
- Native CuePoints `.cptsp` project exchange remains unavailable.
- Routing preferences are stored per track in this first iteration.
- Foreground operation; no background playback mode.

## Source layout

| Path | Purpose |
| --- | --- |
| App/Views/ | Adaptive workspace, cue editor, timecode controls, output map |
| App/Services/ | Persistence, media import, waveform, audio rendering and transport |
| Core/ | Portable project, cue, frame-rate, routing, and CSV models |
| CoreC/ | Original portable LTC encoder |
| Tests/ | Swift core tests and independent PCM LTC tests |
| AppleTests/ | iOS audio, media, and cue-workflow tests with a one-second reference movie |
| scripts/ | Reproducible Xcode project generation |

## Technical references

- [CuePoints audio-output workflow](https://cuepoints.com/docs/audio-output)
- [CuePoints offset and pre-roll](https://cuepoints.com/docs/tracks-media)
- [Apple: prepare for iPhone Duo](https://developer.apple.com/iphone-duo/prepare/)
- [Apple: AVAudioPlayerNode](https://developer.apple.com/documentation/avfaudio/avaudioplayernode)
- [Apple: AVAudioEngine](https://developer.apple.com/documentation/avfaudio/avaudioengine)
- [SMPTE ST 12-1:2014](https://pub.smpte.org/latest/st12-1/st0012-1-2014.pdf)

Independent source; no CuePoints code, branding, or assets are included.
