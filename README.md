# MPC Studio 2 Control for REAPER

A REAPER script that maps every pad, button, the jog wheel and the touch strip of the Akai MPC Studio mk2 to REAPER actions, with pad and button light feedback.

## Install with ReaPack

1. In REAPER, open **Extensions > ReaPack > Import repositories** and paste:

   ```
   https://github.com/arpage/reapack-mpc-studio2-control/raw/main/index.xml
   ```

2. Open **Extensions > ReaPack > Browse packages**, find **MPC Studio 2 Control**, right-click it, choose **Install**, then **Apply**.

To remove it, uninstall the package in **Browse packages**, then remove the repository in **Manage repositories**. Your mapping stays in `Data/MPC Studio 2 Control` in the REAPER resource folder until you delete that folder.

## Connect the controller

1. Quit the MPC software. It takes over the controller while it runs.
2. In **Preferences > MIDI Inputs**, enable the MPC Studio's **Public** port for **control messages only**. Leave its normal input off, so the buttons' own notes don't reach your tracks. To play notes, see [Play notes](#play-notes).
3. In **Preferences > MIDI Outputs**, enable the matching output. The lights need it.
4. Run **MPC Studio 2 Control** from the action list.

If the script picks the wrong port, open **Settings > Detect input** and press a button on the MPC. You can also choose both ports by hand there.

## Use

- **EDIT**: touch a control on the MPC, or click it in the window, then choose what it does.
- **LIVE**: the MPC runs your assignments.
- **Hide window** or closing the window keeps the script running in LIVE mode. Run the script again to bring the window back. **Settings > Stop the script** ends it.
- Hold **Shift** on the MPC for a second layer on every control.
- The pads have eight banks, A to H. The bank buttons select A to D, and Shift selects E to H.
- Each control can run a REAPER action (including your own scripts and custom actions), a MIDI editor action, or a built-in function such as "Select track 5".
- The touch strip controls volume, pan, the last touched track FX parameter or the play rate.
- The window shows the note each control sends as decimal / hex / name, such as `60 / 3C / C4`. The line at the bottom shows the last one received.
- Any button the script doesn't know appears in the window when you press it, and you can map it too.

**Settings** also has export and import, and an option to start with REAPER. That option adds a few marked lines to `Scripts/__startup.lua`. Turn it off before you uninstall.

## Play notes

Any pad or button can play a note: choose **Built-in function > MIDI > Play note** and enter a number or a name, such as `36` or `C2`. Pad bank F starts with the 16 notes from C2 (bottom left) to D#3 (top right).

The notes go where REAPER's virtual MIDI keyboard goes. Arm a track, turn on its input monitoring, and set its input to **MIDI > Virtual MIDI Keyboard** or **All MIDI Inputs**. They are sent on channel 1, with the velocity you play.

A script runs about 30 times a second, so these notes can be up to about 1/30 second late.

## The MPC's screen

The screen shows four lines of text, over a picture if you choose one. Click the small copy of the screen in the window to edit the text, or use **Settings > MPC screen**. Your text can include these fields:

| Field | Shows |
| --- | --- |
| `{icon}` | Transport state as an icon: stop, play, pause, record, or record with a plus for overdub |
| `{state}` | Transport state as a word |
| `{position}` | Measure and beat |
| `{time}` | Minutes and seconds |
| `{tempo}` | Tempo |
| `{track}` | Selected track number and name |
| `{project}` | Project name |
| `{bank}` | Pad bank |
| `{last}` | The last thing you ran from the MPC |

Lines of up to 10 characters are shown large. The font has plain English characters only. PNG and JPG pictures work, and look sharpest at 160 x 80 pixels.

If the screen stays on the Akai logo, use **Settings > MPC screen > Test the screen and pads**. The screen and all 16 pads should turn red for 8 seconds.

## Default mapping

| Control | Normal | With Shift |
| --- | --- | --- |
| Pads, banks A to E | Select, mute, solo, arm track 1 to 16, go to marker 1 to 16 | |
| Pads, bank F | Notes C2 to D#3 | |
| Rec, Stop, Play, Play Start | Record, stop, play, pause | |
| Locate | Insert marker | Return to the start of the project |
| Overdub | Record on top of existing MIDI | Arm the selected tracks |
| `<<` `>>` | Back or forward one measure | Previous or next marker |
| `<` `>` and the jog wheel | Cursor by grid | Jog wheel: previous or next track |
| `-` `+` | Zoom | Selected track volume |
| Undo | Undo | Redo |
| Touch strip | Selected track volume | Selected track pan |
| Touch Strip button | Next touch strip target | |

The window shows the rest.

Overdub needs at least one armed track. It switches armed MIDI tracks to REAPER's "MIDI overdub" record mode, and puts their own record mode back when recording ends. Press Overdub or Rec again to stop recording. Armed audio tracks record as usual.

## Limits

- FX on items (take FX) can't be controlled from the touch strip.
- Pad lights and the MPC's screen need a REAPER version with `SendMIDIMessageToHardware`. REAPER 7.03 or newer is recommended.

## Publishing a new version

1. Change `@version` and `@changelog` at the top of the script, commit and push.
2. Run `reapack-index`, then push again.

## Credits

The screen font is [font8x8](https://github.com/dhepper/font8x8) by Daniel Hepper (public domain). The controller's MIDI messages and screen format come from [bcrowe306/MPC-Studio-Mk2-Midi-Sysex-Charts](https://github.com/bcrowe306/MPC-Studio-Mk2-Midi-Sysex-Charts).
