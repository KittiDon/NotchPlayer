# NotchPlayer

An Apple Music player that lives in the MacBook notch, with a matching player on the lock screen.

- **In the notch:** a small pill shows the album art and a live waveform while music plays. Hover
  and it swells; click and it opens into a full player with the title, a progress bar, and buttons for
  favourite, previous, play/pause, next and audio output. It closes when the pointer leaves.
- **Audio outputs:** the output button lists every device, the current one first. Tap a row to
  switch, drag the selected row to set the volume.
- **On the lock screen:** a Liquid Glass card, always showing the last track played. Like the iPhone's,
  it has a favourite star at the left of the controls and an audio output button at the right, which
  opens the outputs list right on the card.
- **Album view:** click the artwork on the lock screen and it fills the screen, over the same flowing
  background Apple Music makes from the album's colours, with the lock screen's own clock and a slim
  player. ✕ or the artwork closes the view.
- **Lyrics:** the speech bubble at the top left opens them beside the artwork. Lines glide up one after
  another, words fill as they're sung and held notes glow, where the timing exists. Click a line to
  jump to it, or scroll to read ahead.
- **Claude Code in the notch:** while [Claude Code](https://claude.com/claude-code) works, its
  little mascot takes over the pill, with a live count of the tokens it writes (its agents' too). When
  it finishes, the pill shows how long it took. Music carries on in a small bubble beside it.
- **Liquid Glass** on macOS 26 and later, with a blur on older systems.

In the notch, click the artwork to open Music. While Claude is showing, click the mascot to open Claude,
or anywhere else on the pill for the player. Right-click the notch for glass options, to turn Claude
Code off, and to quit.

## Requirements

- A Mac with Apple Silicon and a notch, macOS 14 or later (Liquid Glass needs macOS 26).
- Apple Music. Other players are ignored.

## Build

```sh
./build.sh
open build/NotchPlayer.app
```

`build.sh` builds with plain `swiftc`, no Xcode needed. If `/Applications/NotchPlayer.app` exists, it
also replaces that copy. If this Mac has a code-signing certificate named "KittiDon Local Signing", it
signs with it, so the permissions macOS asks for (audio for the waveform, Automation for the star)
survive rebuilds; otherwise it signs ad-hoc and macOS asks again after every build.

## How it works

- **Now playing:** macOS 15.4 and later only answer now-playing requests from Apple's own apps, so
  NotchPlayer embeds a small background helper, `NotchMRHelper`, whose bundle ID starts with
  `com.apple.`. It reads the private MediaRemote framework and sends play/pause/next/previous. The
  app and helper talk over distributed notifications. When Music is paused while another app plays,
  the app reads Music directly with AppleScript.
- **The notch:** a borderless panel above the menu bar. Every part of it animates from one frame
  value, so the shape, artwork and waveform move together.
- **The lock screen:** a window in a private SkyLight space, shown on `com.apple.screenIsLocked`
  and hidden on unlock.
- **The background in the album view:** Apple Music's own, from the private MediaCoreUI framework
  (macOS 26 and later). `Interfaces/` describes the two calls used, so the compiler can check them. It's
  linked weakly, and older systems get a simpler background drawn by the app.
- **The clock in the album view:** the lock screen's own, from the private LoginUIKit framework, in
  the style set in System Settings and in the same place.
- **The waveform:** listens to Music's audio output (macOS asks for permission). Nothing is recorded.
- **Claude Code:** reads the status files and token counts Claude Code already keeps in `~/.claude`.
  Nothing is installed into Claude Code, no settings are changed and nothing leaves the Mac.
- **The live token count:** Claude Code logs a message's tokens once the message is finished. Until
  then the app works them out from Claude's recent pace, and only while macOS's own byte counts (the
  ones `nettop` shows, from the private NetworkStatistics framework) say a reply is arriving. They show
  that something is received, not what. The logged number then replaces the estimate.
- **Lyrics:** come from [LRCLIB](https://lrclib.net), a free, open database. Only while the lyrics are
  open, the app sends it the song's title, artist, album and length. Answers are kept in
  `~/Library/Caches/NotchPlayer`.
- **Favourite:** sets Music's favourite flag with AppleScript (macOS asks for permission the first
  time).

This uses private macOS APIs, so a future macOS update may break it.

The mascot is Claude Code's and belongs to Anthropic. This project isn't affiliated with them.

## Debug flags

- `--preview-lock` shows the lock-screen card on the desktop. `--preview-lock-behind` does the same
  behind every other window.
- `-claudeHome <folder>` reads Claude Code's status from another folder.
- `--glass-lab` opens a window for tuning the glass.
- `./snap.sh` asks the running app to render its views into `shots/`.
