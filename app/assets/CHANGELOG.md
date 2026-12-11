# Changelog

What changed in each C.A.W release, newest first. C.A.W is in open alpha: expect rough edges and unexpected issues.
Versions keep the `-alpha.N` suffix until the official release.

## 1.1.4-alpha.8 (2026-12-11)

The control kit across the transport, App settings, the effect browser and the project menu; LV2 plug-ins.

### New
- **Your plug-ins in the effect browser:** installed CLAP and VST3 plug-ins now show up in "+ FX" and "Instrument…" the same way the built-in effects do, and add to a track the same way.
- **Isolated for C++ components, and plug-in hosting in the app:** the Add sheet's Isolated button now works: the component runs in a separate helper program beside C.A.W, so a crash there can't take C.A.W down (it is not a sandbox). Stereo effects and generators only for now: an instrument chosen as Isolated fails to load and is asked about again next time.
- **LV2 plug-ins:** on Windows and Linux, LV2 plug-ins installed in the usual folders now show up in the effect and instrument browser next to CLAP and VST3 ones, and load under the same Isolated, Trusted or Blocked choice.
- **Play together in live sessions:** ask to lead from the Live session sheet, and everyone who accepts hears your Play, Stop and position on their own device, started together on each one's clock.
- **Plug-ins in exports:** a project's CLAP and VST3 plug-ins now play in WAV exports, loops, freezes and bounces, not only live.
### Changed
- **AI helper tools:** an AI can check a narrow EQ move and try ideas while you host live.
- **A cleaner effect browser:** "+ FX" and "Instrument…" open a browser that fits the rest of the app, with bigger rows and tabs that are easier to tap.
- **Lighter when nothing plays:** a project with many tracks costs far less while it plays nothing or its tracks have fallen silent, and the engine's background threads wake far less often while stopped. On a test machine, the engine did 60–69 % less work with 16 and 64 silent tracks, and its threads woke about 28 times a second instead of 400. Everything sounds exactly as before.
- **Heavy songs on a phone's slow cores:** when Android runs the audio on one of the phone's small, slow cores and a song is heavy for it, the engine can now move the mix to helper threads, which should run on the fast cores, when that helps. It measures whether it does, and goes back on its own when it doesn't, when the audio moves to a fast core, or when the song gets light again. One heavy instrument on a track gets this help too. The sound is the same, bit for bit.
- **Plug-in trust covers a plug-in's own libraries:** your Isolated or Trusted choice for a CLAP, VST3 or LV2 plug-in now also covers the libraries that ship inside it, so a plug-in whose library is swapped asks for your choice again.
- **Project menu:** tapping the project name opens a short menu in groups instead of one long list: Rename, Branches…, Save a copy (was Duplicate) and Save as template…; All projects… and New project… (Blank or a template); App settings…; then Export… and Live session and AI….
- **App settings on the new controls:** every setting row is at least 48 dp, numbers are fields you drag sideways, tap to type or double-tap to reset, and lists are fields you drag through or tap for the list.
- **App settings in twelve sections, with search first and folding groups:** Audio device, Recording, MIDI and controllers, Piano roll, Arrange, Code and keys, Look and feel, Projects and export, Performance, AI, Privacy and updates, and About and help, each a few named groups in the order you think in.
- **Tempo and timing:** the tempo, tap tempo, time signature and the song's swing are set in one panel, opened from the tempo readout, Arrange's project settings, the track cards and the tempo lane's name.
### Fixed
- **AI device reads:** an AI reading a device sees every value it set, including ones equal to the default, so a batch of settings no longer looks like only the first one landed.
- **AI mix tools while you play:** a track with notes that measures as silent is rendered once more before it is called silent, and a render plays automation you are writing as saved; a track that really is silent is named as muted, soloed out or at fader 0.
- **AI helper:** a few answers from the AI tools read more truthfully.
- **Exports with your own C++ components:** a song that uses a component you built or loaded now exports, freezes, bounces and renders for the AI tools as it plays, instead of failing with "not loaded". The component keeps the trust you chose for it. A component you have Blocked is never used by an export, even before playback lets it go.
- **Plug-ins that restart themselves:** a CLAP or VST3 plug-in that asks to be restarted (a new latency, changed inputs and outputs, or a reload) is now restarted while the song plays, keeping its settings, and its new delay is compensated.
- **Tapped notes:** a note tapped into the piano roll always plays its own length, also when its first preview is slow to start on a slow phone; before, it could stop at once.
- **Music video camera:** switching a shot's camera to Auto no longer throws away its keyframes; switching back to Keyframed brings them back, even after saving.

## 1.1.4-alpha.7 (2026-12-09)

Chat in live sessions, and smoother edits while playing.

### New
- **Chat in live sessions:** the Live session sheet has a Chat card where everyone in the session can write to each other, with each message under the sender's name and colour.
  - Enter sends on a keyboard; a badge shows messages you haven't read.
  - Chat is never saved: it stays in memory for the session and goes when it ends or you leave.
  - An AI you brought into the session can read and write in it too.
### Fixed
- **Smoother edits while playing:** a change to a project while it plays, yours or a live session partner's, no longer makes the next moment of audio do several times its usual work, which could crackle in a busy project.

## 1.1.4-alpha.6 (2026-12-09)

### New
- **AI activity panel:** while your AI works in C.A.W, a panel shows its short plan (chords, bars, steps), a chip for every change it makes and its short reply.
  - Each chip says what changed and where it stands; Undo takes it back, and a waiting change has Allow and Deny.
  - On a phone it rises over the song (swipe it down to hide it); tablets, desktop and phone landscape get it on the right.
  - The AI button shows a badge when the AI needs you, and an Android notification when C.A.W is in the background.
- **AI bounce to audio:** an AI connected to C.A.W can bounce a track, a folder or the whole mix to audio, over its clips or a bar range, before or after the fader.
  - The audio lands on a new track or replaces the source (muted and kept, as your own Bounce does); it asks first and is one undoable change.
- **AI connector, more of the app for your AI:** an AI you connect can now do much more of what you can, and check its work.
  - It reads the whole song in bars and beats, patterns as text, the harmony and key, and every instrument's and effect's settings by name.
  - It loads presets, your own included, swaps a track's instrument in place, bypasses effects, sets sidechain keys and puts tracks in folders.
  - Track volume goes up to +12 dB, as on the faders; an automated volume is never overwritten without saying so.
  - A render it adds is an edit you can undo; analysing a span keeps nothing and never asks.
- **AI connector, audio clips:** an AI can reverse, re-pitch, split and copy audio clips, so it can chop and stutter a bounce.
- **AI connector, duplicate the project:** an AI can copy the open song to try a bigger idea on, the same as Duplicate in the app, and switch to the copy; it asks you first.
- **AI connector, mixing and mastering:** an AI you connect can now level and master your song, and check the mix.
  - It sets track levels to a loudness, against another track, or balances them all, measuring before and after; volume automation moves with the fader.
  - It masters the mix with the built-in EQ, compressor and limiter to a loudness you choose (−14 LUFS by default) under a true-peak ceiling.
  - A mix check reports clipping, masking, stereo width and how each track sounds on a phone speaker, with suggestions, and changes nothing.
  - It can also change the key, master volume, loop range, markers and sections, delete things (it asks first), reorder tracks and effects, switch takes, split and join clips, and generate notes (euclidean, random, arpeggios, chords).
  - Every change answers with what it changed, so it re-reads less.
- **AI connector, pattern copies and automation points:** an AI can copy a pattern under a new name, transposed or cut to some of its bars, add or remove single automation points, read a lane in bars and beats, and sees the song's markers and sections.
- **AI connector, listening for timing and loudness over time:** an AI's listen can check each track's hits against its notes (early and late in ms, the worst ones named) and give the loudness and peak of every bar; spans in the middle of a song play two bars first so echoes and reverbs are already going.
- **AI context:** your AI now has a music guide shipped with C.A.W, and context of yours that stays on your device.
  - Settings › AI › AI context: write About me and a Persona (how the AI should behave), add or import up to 20 .md or .txt context files, and read or edit Your AI notes.
  - The AI keeps its notes about your taste and way of working up to date as it learns; every change shows in the activity panel.
  - Your words win: About me and Persona first, then your files, then the AI's notes, then the guide. None of it is sent with telemetry or feedback.
- **More for your AI in C.A.W:** it can point you at a spot (loop bars 9-12, move there and play, with a question), make several changes as one undoable step, insert, delete, copy or move whole bars across every track, and add an LFO, envelope, steps, random or macro to a knob in one go.
  - It can read your other saved projects without opening them, to borrow chords or ideas.
  - It can hear a track's instrument on its own (brightness, attack, decay, the pitch and the harmonics), and measure the mix before and after a change.
- **Branches:** try an idea on a copy of your song without risking the original, then merge it back or drop it.
  - Project menu › Branches… lists your branches; New, Switch, Merge into main and Discard. The top bar shows the branch you're on.
  - Merging keeps a restore point of main first and is one undo step. When both sides changed, each track comes from the side that changed it.
  - An AI connected to C.A.W can make a branch before a big change, and tells you how to keep or drop it.
- **Swing:** a Swing slider for the song in the project settings, from straight to a full triplet feel, on a 1/8 or 1/16 grid.
  - Tracks, clips and patterns can have their own swing (Swing in the track and clip menus and in the piano roll's menu), or stay straight while the song swings, and Match the song gives them back.
  - Nothing is written into the notes: moving the slider moves them at once, live and in exports, and the arranger and piano roll show where they play.
  - Rook's own pad swing and groove now add to the song's swing.
  - Your AI can set swing too.
### Changed
- **AI connector, stereo per track:** the mix check reports each track's stereo width, not only the mix's.
- **The fader trims volume automation:** on a track with volume automation, the fader now raises or lowers the whole automated level instead of doing nothing, while playing and in exports alike.
  - A small A on the fader shows that a track's volume is automated.
  - New volume lanes start flat at 0 dB, and writing volume automation records it relative to the fader.
  - Older projects open sounding as they did.
### Fixed
- **AI connector, low notes:** an AI's listen reads a low bass note as the right note (a D2 bass used to read as C# or F#).
- **AI connector, built-in presets:** a built-in preset an AI loads now sets the device exactly as the preset browser does, and the AI reads and sets each value against the device's current mode, so a compressor's Bus mode no longer reads as broken.
- **AI connector, silent measurements:** the mix tools (level, master and mix check) now render again when a track comes back completely silent while its notes play, then say so instead of reporting -200 dB; every AI render waits for the engine to catch up with the latest edits first.
- **AI connector, undo:** an AI can undo a track it added between other tracks (inside a folder, or a bounce's new track); it used to be refused as changed.
- **Smoother screen while an AI edits:** the AI connector's edits are gathered into one update every 100 ms and the project is encoded off the UI thread, so the arranger no longer stutters or jumps while an AI works.
- **Faster fader moves with play-ahead:** moving a track's or bus's fader no longer renders the whole song again; only the tracks that fader feeds come back to live, so big songs keep playing smoothly while you mix.
- **Clips that changed length by themselves:** a pinch zoom with a finger on a clip's edge no longer resizes the clip; only a one-finger edge drag does, and it undoes in one step.
- **Undo history kept whole:** opening or backing up a project while its latest edits were still being written could cut a few of those edits from its revision log; they are now always kept.
- **Typing in dialogs and the command line:** a key typed into a rename or other field in a dialog or sheet no longer moves the focus to a button that starts with that letter, so Backspace keeps working in the field (#20); arrows and Enter stay in the field too. In the `:` command line, Backspace and the arrows edit the field where the cursor is, and what it shows is the command that runs.

## 1.1.4-alpha.5 (2026-12-08)

### New
- **ChatGPT can use the AI connector (groundwork):** with the public tunnel on, a secret link lets ChatGPT add C.A.W as a custom MCP server with "No authentication", since ChatGPT can't send a token.
  - Off unless turned on; never on the local network; each tunnel start and stop makes a new link. `caw-server` offers the same link behind your own HTTPS address.
  - Tools that only read are marked as such, so ChatGPT asks only before changes. In the app it is the one link **Let an AI in** gives every AI (see the AI helper).
- **AI connector, edits a user makes:** an AI working through the connector can now change what is already in the song, each change one undoable step.
  - Notes: move, lengthen, delete, velocity, quantize, legato, reverse, invert and humanize, in the clip at a bar or in a pattern.
  - Clips: move, trim, loop, fades, gain, mute and lock.
  - The tempo, tempo changes and time signatures; automation lanes; a track's colour, output and sends.
  - Deleting notes, an automation lane or a send still asks you first.
- **AI connector, groundwork for the AI helper:** an AI working through the connector can now act on plain requests and listen.
  - Small edits land at once as one undoable step with a note of what changed; new tracks, deletes and renders still ask you first.
  - It knows where the playhead is and what you selected, so "put a kick here" lands there.
  - It can render part of the song to a WAV into the project, onto a track or into a sample folder, and measure its levels, loudness, spectrum and hits.
- **AI helper:** let an AI app you already use (Claude, for example) read and edit your song, from the project menu's **AI helper…**.
  - Once it's in, your AI app can see the song and build in it. C.A.W has no AI of its own and sends nothing anywhere.
  - Before an AI changes something you haven't allowed, a sheet asks you, over whatever you're doing, with the music still playing: **Deny**, **Allow once** or **Always allow** that kind of change.
  - Each of the AI's edits can be undone on its own from the AI helper, apart from your own undo.
  - **Settings › AI** sets what runs without asking, lists what you always allowed (revoke any), makes a new token and turns the activity log on or off. It listens on this device only unless you choose your local network.
  - **One link for every AI:** turn on **Let an AI in**, wait for the link, copy it and paste it into your AI app's connectors (Claude, ChatGPT or any MCP app) with no authentication. It works on mobile data too, through Cloudflare. Anyone with the link can ask to edit, so keep it to yourself; every request still asks you first, and the link changes each time it restarts.
- **Public tunnel for the AI connector (groundwork):** the Android and Windows apps now carry cloudflared, so the AI connector can be reached by a cloud AI such as a claude.ai custom connector through a Cloudflare Quick Tunnel.
  - Off unless turned on; each start gets a new address and a new token. The screen to turn it on comes later.
- **Dedicated server (optional):** `caw-server` hosts live sessions on a machine that stays on, for Linux (x64, Arm64), Windows or Docker (`ghcr.io/kmandevr/caw-server`).
  - Start it with one command; it prints a pairing code and QR code that claim it for your device.
  - Every setting (port, who may connect, limits, port opening, logs, storage, the AI connector) is in one settings file and can be changed by its admins.
  - `caw-mcp` connects AI apps that launch MCP servers as programs to C.A.W's AI connector.
  - The app's screens for managing a server come later.
- **Live sessions across networks:** host from mobile data and join people on other networks, from **Live session…**.
  - Choose who can join: this network only, people with an invite, or with a password. Anything beyond this network works on mobile data, and the sheet says so.
  - Without Wi-Fi, the sheet explains how to host instead of failing.
  - While hosting, the sheet shows whether people can reach you over the internet, only on this network, or not, and why.
  - Share an invite link, join a host by its address, keep saved servers and pair your own caw-server with its QR link or code.
  - New **Settings › Collaboration**: router port opening, STUN (asked first), switching to a better connection, and more under Advanced.
- **Live sessions:** make music together on the same song over your local network, from the project menu's **Live session…**.
  - Host a session or join one from an invite; the host lets each person in, sets their role and chooses the contribution rights.
  - Everyone sees who is there, what each person has selected and which tracks are locked; sounds arrive as they are needed.
  - Only the host, and the people the host gives a copy to, keep the song afterwards.
### Changed
- **Updates show their progress everywhere:** one card in Settings, Install another version and the update prompt shows the download with MB and percent, then Installing…, then Restart to finish or the error with Retry.
  - A chip in the top bar keeps showing it on the other screens, and Android shows it in a notification.
  - Only one update runs at a time: the other Update buttons wait and say what is running.
  - Fixed: a cancelled or refused Android install now says why; Retry reuses the finished download; an automatic update no longer downloads while C.A.W may not install apps; the downloaded update is cleared after it installs.

## 1.1.4-alpha.4 (2026-12-08)

Live sessions on your local network, switched on.

### New
- **Live sessions:** make music together on the same song over your local network, from the project menu's **Live session…**.
  - Host a session or join one from an invite; the host lets each person in, sets their role and chooses the contribution rights.
  - Everyone sees who is there, what each person has selected and which tracks are locked; sounds arrive as they are needed.
  - Only the host, and the people the host gives a copy to, keep the song afterwards.

## 1.1.4-alpha.2 (2026-12-04)

Swiping C.A.W away closes it; notification sounds no longer pause playback, with an option to silence them; C.A.W's sound plays as music on Android; plus collaboration groundwork (project history log with crash recovery, content-identified samples).

### Changed
- **Android audio:** C.A.W's sound now plays as music, not game audio, on Android, and recordings ask for the unprocessed microphone.
  - The route diagnostics include the phone's audio mode.
- **Closing C.A.W on Android:** swiping it away from Recents now really closes it: playback and recording stop, your project is saved, and the sound and the playback notification go with it.
  - Notification sounds no longer pause or lower C.A.W's playback; calls and other music apps still pause it.
  - New in Settings › Sound (Quality and buffer, More): **Silence notification sounds while C.A.W is open**. Notifications still show but make no sound while C.A.W is in front or playing, through a Do Not Disturb rule of C.A.W's own that goes off when you leave; your own Do Not Disturb settings are never changed. Off by default; it asks for Do Not Disturb access the first time, and needs Android 10 or newer.

## 1.1.4-alpha.1 (2026-12-04)

Groundwork for live collaboration: a per-person view file beside each project, the standalone session host and an encrypted network link (not switched on yet).

## 1.1.3-alpha.22 (2026-12-03)

The complete 1.1.3: a Play-ahead switch and live settings on the Performance page, audio clips playing ahead, cheaper effect edits while playing and Benchmark saving fixed.

### New
- **Play-ahead switch and settings on the Performance page:** each section ends with the settings you change while a project runs: CPU has Play-ahead on or off, the performance profile and the frame rate; Audio the buffer size and audio mode; Heat Keep awake; Core the Benchmark.
### Changed
- **Audio clips play ahead too:** tracks of WAV clips are now worked out ahead like the others, and stay live only while they may play the input (monitoring on, or auto and armed).
### Fixed
- **Saving a Benchmark works:** Save JSON now writes to a new file on Android instead of only replacing an existing one, and says why if the system refuses.
- **Editing an effect while playing costs less CPU:** when play-ahead falls behind on a track whose effect you are changing, the catch-up now runs at the playhead's pace and never waits, so editing no longer pushes the load far above earlier builds.

## 1.1.3-alpha.21 (2026-12-03)

Jumping the playhead while playing fades the old position out first, so it no longer clicks.

### Fixed
- **No click when you jump:** pressing Play at another spot while the song plays now fades the old spot out over 5 ms before the new one fades in, instead of cutting it off mid-wave.

## 1.1.3-alpha.20 (2026-12-03)

Play-ahead works on several cores, a RAM budget sets how much memory C.A.W uses, and edits further along keep tracks playing ahead.

### New
- **RAM budget:** Settings › App › Performance and the Performance page's Memory section set how much memory C.A.W may use, on one bar split into plug-ins, the engine and play-ahead.
  - Drag the total slider and the two dividers; each part shows its MB. Auto split gives play-ahead half (up to 256 MB, all it can use), plug-ins 20% and the engine the rest, at least the 1 GB it had before, and follows the total until you drag a divider.
  - Play-ahead's part sizes its rings while playing; the engine's part caps decoded samples and clips; nothing caps plug-ins, so their part is shown beside the app's measured use.
### Changed
- **Edits later in the song keep playing smoothly:** changing notes, a clip or a track's length further along than what is playing now no longer makes that track's prepared audio start over; it plays on and picks up your change when it gets there. An edit right at the playhead still lands within a third of a second, as before.
  - A note still sounding when you edit something else in its pattern now plays on untouched, instead of briefly re-gliding its pitch, resetting its expression or cutting a slide short.
- **Play-ahead uses more cores:** tracks are now worked out ahead on up to three of the phone's fast cores at once instead of one, so more of a big project plays ahead, and after a jump more tracks get back ahead quickly.

## 1.1.3-alpha.19 (2026-12-03)

Jumping back while playing replays what you just heard instead of working it out again, and tracks play ahead again sooner after a jump.

### Changed
- **Jumping back costs nothing:** jumping back a few seconds while playing replays what you just heard on tracks you haven't changed, instead of working everything out again, so jumps around the playhead no longer load the phone.
  - After a jump, tracks also start playing ahead again sooner on phones.

### Fixed
- **No echo of a note you didn't hear:** jumping while playing (or starting over) no longer plays the echo or tail of a note the phone had worked out ahead but you never heard.

## 1.1.3-alpha.18 (2026-12-02)

Cut corners, solid sliding motion and a clear folder button on every folder.

### Changed
- **Solid motion and cut corners:** panels, pages and the effects chain now slide in and out as solid surfaces instead of fading, the same way for the same kind of action, and Settings under Arrange's settings icon animates too.
  - Corners are cut at 45° on panels, sheets, buttons, chips, effect cards, clips and track headers; Settings › Appearance and feel › Corners switches to Soft or Rounded.
  - Every folder header has a clear folder button that cycles open, small (thin bars) and collapsed (hidden).
  - Lists fade softly at an edge with more past it, and the editing panels and effect cards are larger.
  - Motion Off and Reduced are respected throughout.

## 1.1.3-alpha.17 (2026-12-02)

The "small room" sound is gone, edits and restarts spike less, other apps pause when C.A.W plays (headset and car buttons work), Back goes back, and the startup is smoother.

### New
- **Plays nicely with other apps' audio (Android):** pressing Play or Record pauses music or video another app is playing, and when another app starts playing or a call comes in, C.A.W pauses (press Play to carry on).
  - Headset, car and watch buttons control C.A.W: play, pause, stop, and next or previous to jump to the next or previous marker (with none, the next bar or back to the start).
  - The playback notification is now a media notification with Previous, Play/Pause, Next and Stop.
### Changed
- **A smoother startup:** the crow draws itself more slowly (about 3.5 seconds) and evenly, the loading steps tick off one after another instead of in a burst, and the screen fades away more gently.
  - If loading takes longer than the animation, the waveform keeps breathing behind the crow until it is done.
  - Settings › Appearance and feel › Full startup animation off still skips to the app as soon as loading is done.
- **App icon (Android):** the crow sits in the middle of the home-screen icon.
### Fixed
- **Back goes back:** Android's Back button and its edge-swipe gesture no longer close the app. Each Back takes one step: an open menu, sheet or dialog closes, then Select mode (or a Files subfolder, or the track cards) is left, then the page in front closes, then the section you came from comes back; at Arrange with nothing left the app goes to the background and keeps playing.
  - On Windows the mouse's Back button and Alt+Left go back the same way.
- **Play-ahead after a jump, Play or an edit:** on phones, when a group of tracks starts playing ahead again it no longer costs the audio thread twice its usual work for a moment, and groups may play ahead again more readily after a jump or Play.
- **No more "small room" while playing:** after a track or group playing ahead came back live at once (a dropout of its thread, a mute, a fader move inside a folder), the part it had already played ahead went through its echoes and reverbs a second time, so tails sounded doubled, like a small room, until they died away.

## 1.1.3-alpha.16 (2026-12-02)

Changing an effect on a track inside a folder, send or modulated group no longer re-renders the group.

### Changed
- **Editing a routed track that plays ahead keeps it ahead:** a knob on a track in a folder, on a track with sends or sidechains, or on a bus no longer brings the whole group of tracks back onto the audio thread.
  - While a device's page is open, its changes are heard within a few hundredths of a second.

## 1.1.3-alpha.15 (2026-12-02)

Songs with LFOs play ahead right after Play, and the Benchmark's play-ahead check restarts, edits and seeks mid-step.

### Changed
- **Benchmark's Play-ahead check:** it now stops and plays again, moves an effect, mutes a track and jumps while it runs, and reports what each of those did to play-ahead (tracks rendered again, hand-backs, underruns and the slowest callback after it).
### Fixed
- **Modulated tracks playing ahead:** two tracks moved by modulators could, now and then, briefly hear each other's modulation when one had to catch up; each now works its modulation out on its own.
- **Play-ahead with modulated tracks:** after Play or a jump, a song whose LFOs move tracks in folders or sends goes ahead in one step within about 40 ms, instead of rendering part of it ahead, dropping that and starting again a quarter of a second later.

## 1.1.3-alpha.14 (2026-12-02)

Changing an effect re-renders only that effect and the ones after it, and the Benchmark shows where play-ahead's thread runs.

### Changed
- **Play-ahead's thread:** runs as an ordinary high-priority thread instead of copying the audio callback's scheduling, so the system can move it to a fast core when it is busy; the Benchmark's results show where it ran.
- **Editing a track that plays ahead keeps it ahead:** turning an effect's or instrument's knob, switching a device off or changing its automation no longer brings the whole track back onto the audio thread.
  - Only the device you change and those after it run again, from where they had got to; the instrument and the devices before it keep their head start, and nothing is rendered twice.
  - While a device's page is open, or a finger is on the track's effects, its changes are heard within a few hundredths of a second.

## 1.1.3-alpha.13 (2026-12-02)

Folders, buses, sends, sidechains and synced modulation now play ahead too, and the Benchmark counts dropouts.

### Changed
- **Benchmark verdicts count dropouts:** a live step that dropped out is over budget, however low its average, and the Quick and Full buttons give their real lengths (about 4 and 10 minutes).
- **Play-ahead for routed and modulated tracks:** folder buses, nested folders, tracks that receive sends, effects keyed by another track and tracks moved by LFOs and other tempo-driven modulators now render ahead too, with everything that feeds them, and sound exactly as live.
  - A mute, fader or send move on a track feeding a folder or a send is heard at once, as before.
  - Song-locked modulators now keep the same phase however the audio is buffered (a tiny shift at loop ends).
  - A track you are touching keeps what it feeds live, as before.
  - The Benchmark's live steps now report how many tracks played ahead (they always said none) and why each other track stayed live.

## 1.1.3-alpha.12 (2026-12-01)

A Performance page behind the CPU meter, a Benchmark that measures live play first, and nothing muted for load.

### Changed
- **Nothing is muted for load:** when the device can't keep up, C.A.W no longer mutes a track or switches to Lightweight on its own; you hear the overload instead and decide what to change.
- **The Performance page:** a tap on the CPU meter now opens a full page instead of a small sheet.
  - At the top, how it is going ("Running well · 4% live", or "Struggling · 92% live · 3 dropouts") and, after dropouts, suggestions with a Do button: freeze the heaviest track, raise the buffer one size, or switch to the Lightweight profile. Nothing changes until you tap Do.
  - Below, sections that open for detail: CPU (live, play-ahead's share, the worst reading and a 30-second graph), Audio, Memory, Heat, Top costs (the heaviest tracks and devices) and Core.
  - A small dot on the CPU meter shows while there is a suggestion; nothing pops up.
- **The Benchmark measures live play first:** songs and every instrument, effect, send, modulation, automation and long clip play live through the device, and those decide the result. Play-ahead gets a short check of its own at the end.

## 1.1.3-alpha.11 (2026-12-01)

Play-ahead now re-renders only what you change, and moving knobs costs less.

### Changed
- **Smoother editing while a song plays:** an edit, a new track, a send, a rename or a mixer move now brings back to real time only the tracks it changes, instead of every track.
  - After Play, a jump, a quick pause and resume or an edit, tracks are prepared ahead again within a moment instead of after 3 seconds, and tracks coming back to real time do so one at a time.

## 1.1.3-alpha.10 (2026-12-01)

A fix for projects that wouldn't play after switching projects or pausing with play-ahead on.

### Fixed
- **Projects other than the first one played wouldn't play:** after tracks had been playing a few seconds, pausing, stopping or opening another project could leave Play doing nothing (the playhead jumped to the start but didn't move, and nothing sounded) until the app was restarted. Play, pause, seeking and opening projects now always work.

## 1.1.3-alpha.9 (2026-12-01)

Play-ahead: tracks you aren't touching are prepared a moment ahead, so heavy songs play smoother on phones.

### Changed
- **Heavy songs play smoother:** tracks you aren't touching are prepared ahead on a separate thread, so a song full of big instruments and effects stutters less on a busy phone. A track plays live again before you change it: opening its device or code, putting a finger on its controls, playing it from the keys or pads, arming or monitoring it and writing its automation all bring it back first, and it sounds exactly the same either way.

## 1.1.3-alpha.8 (2026-11-28)

A speed pass for phones, Windows and Linux: Kestrel, the effects and the engine do the same work in less time, and everything sounds the same except the chorus fix below.

### Changed
- **Effects are faster:** both channels of a stereo effect run as one pair, and work that changes nothing is skipped, with no change to the sound. Multiband dynamics and the limiter, phaser and Imager take about half the time, and the Resonator under a third.
  - An effect moved to a project at another sample rate now rebuilds its filters for that rate.
- **Heavy songs stutter less:** the master loudness meter does no work until something reads it, the engine also spreads a song across your CPU's cores when single callbacks spike (not only when the average is high), and on Android it asks the system to keep the audio threads off the slowest clock.
  - The Benchmark reports how often the cores were shared (`mix_pooled_pct`) and whether Android granted the clock request (`util_clamp`).
- **Kestrel is faster:** its oscillators read their tables four samples at a time and automation reworks only the part of a voice it moves, about a third less CPU on warped and FM patches with no change to the sound.
  - An Osc FM oscillator now follows its modulator's tuning when that tuning is automated or modulated.
### Fixed
- **Kestrel's chorus sweeps again:** with every knob still, its delay drifted to one end instead of following its LFO; patches with the chorus on now shimmer as designed (Tonewheel organ, Additive organ, Comb choir and others).

## 1.1.3-alpha.7 (2026-11-27)

Under the hood for this one: every device now has a lasting identity, so its history and automation follow it when you move it.

### Changed
- **A device's history follows it:** move an effect up or down its chain, or to another track, and its page's undo steps and its automation lanes stay with it, instead of stopping at the move. Older projects load as before.

## 1.1.3-alpha.6 (2026-11-26)

Curlew gets three new winds, and the piano's top notes ring as long as the real one.

### New
- **Piccolo, Oboe and Tuba in Curlew:** the piccolo sings up to A7, the oboe plays B3 to F6 with its reedy double-reed voice, and the tuba gives a deep, round brass bass from B1. Each is shaped by a free recording of the real instrument. The cards now sit in two rows, woodwinds over brass, with a drawing for each new instrument. (A bassoon was tried; its low notes spoke too slowly to feel playable, so it waits for a better model.)
### Fixed
- **Starling's top octave rings longer:** the piano's highest notes now sustain as long as the recorded piano's do (2-3 s at C7-C8, was 1.3-2).
- **The tuba's notes end cleanly:** no click as a note stops.

## 1.1.3-alpha.5 (2026-11-26)

Bittern breathes and fills the hall like a real organ.

### Changed
- **Each division has its own wind:** a big pedal chord sags the Pedal's wind and pulls the manuals a little, as a real organ's shared blower does; the Swell keeps steady under it, and the Antiphonal's Tuba, on high pressure, barely moves.
- **The pipes open on their pallets:** each key's pipes start 1 to 4 ms after it (the big pipes a little later), so a chord's notes never start on exactly the same sample, and a reed still speaks with its brassy flat start.
- **The hall keeps the bass clean:** the reverb no longer booms under the 16' and 32' pedal stops; the organ itself keeps all of its low end.
### New
- **Bittern presets:** *Interstellar whisper* (soft Swell flutes and strings behind nearly closed shutters, deep in the hall) and *Rock organ (pipes)* (bright flutes and the Krummhorn with spitting speech: try it into Drive and the Mod effect's Rotary); *Wall of sound* now has the Antiphonal's Tuba on top.

## 1.1.3-alpha.4 (2026-11-26)

Your notes on alpha.3: the piano's stray sounds, the organ's size and pipes, the tuned percussion's notes and the brass.

### Fixed
- **Starling's piano has no stray sounds:** with the pedal up, only the strings of the keys you hold answer a note (every string used to ring at its own pitch, a semitone or two off the note); a released key now gives only its damper's soft thud, not a ghost tone a quarter of a second later; and the faint ringing partials a loud note carries stop with the dampers instead of sounding on after the key. Noise starts lower (the recordings' own level) and its top end is now heard.
- **Woodpecker plays the note you press on every key**, across marimba, xylophone, glockenspiel, vibraphone, chimes and timpani; before, some keys sounded another note and some ranges only one.
- **Curlew's trumpet, trombone and horn sound like brass:** far less breath noise, and each now has a brass tone of its own, measured against real recordings (trumpet bright, trombone in between, horn dark and round), instead of one dull, clarinet-like sound for all three.
### New
- **Bittern, a wall of sound:** seven more stops, among them orchestral Violin 8', Violoncello 8' and Contrabass 16' as extra ranks of pipes, a Voix Humaine, a Gemshorn and a 10 2/3' Quint; **Chimes** to play with the organ; a **Swell** knob you can automate; **Weight**, the floor-shaking low end that recordings usually lose; and **Spread**, which places the pipes across the room as an organ's are. Every key is now its own pipe, its colour changing from key to key as a real rank's does, and the reeds are smoother.
- **Woodpecker:** **Roll** (a mallet roll on a held note, up to 24 strokes a second) and **Tube detune** (a resonator tuned off its bar, for a wilder vibraphone or marimba).
- **Nightingale's strings keep their low end:** the cello and bass bodies now carry the warmth and weight their recordings have.

## 1.1.3-alpha.3 (2026-11-25)

- **The new instruments, every knob heard:** Starling's Hammer runs from soft felt to hard (about 12 dB brighter), and Soft pedal, Touch, Resonance, Sympathy, Phantom partials and Noise all do what they say in normal playing; the Upright and Felt are their own pianos (the Felt darker and softer, the Upright boxy and shorter-lived), both with the grand's recorded attack processed to match; a key let go under the pedal sounds its damper when the pedal lifts. Curlew's Growl is a real growl and flutter-tongue, its Vibrato is heard at the default, and the sax has a body. Nightingale no longer spikes or buzzes as a note is released, and its vibrato comes in sooner. Woodpecker's Release damps the bars by hand, Attack level adds or removes the mallet's stroke, and the vibraphone's motor is one control.
### Changed
- **Timber has been split into the new instruments:** a project that used Timber now opens with each track on Starling (piano, and for now the plucked strings), Nightingale (bowed strings), Curlew (winds), Woodpecker (mallets), Bittern (a church-like organ) or Kestrel's new Electric piano and Tonewheel organ presets, with its settings carried over as closely as they go, and a one-time note says so. It sounds similar, not identical. Searching "Timber" finds the new instruments.
The realistic instruments get their own pages.

### New
- **Bittern is now a real concert organ, after the Salt Lake Tabernacle's:** 26 of its stops by name, in its divisions (the Great, the Swell and Choir each in its swell box, the Antiphonal's Tuba Mirabilis, and a Pedal with two 32's), from principal choruses and harmonic flutes to celestes, a Hautbois, a Krummhorn and French trumpets, every stop with its own colour. The pedal plays your lowest key as a bass line under your hands (or every key); the mod wheel closes the Swell and Choir boxes and the tremulant shakes them, as on the real organ, while the Great stays steady. Nine registrations in one tap, from a soft accompaniment for a choir to the full organ with the Tuba on top, in a hall that rings like the Tabernacle (about 4 seconds).
- **Starling's crossfade keeps the note's tone:** where the real recorded strike hands over to the modelled string, the model now takes the recording's balance of fundamental, octave and twelfth for each key, so the note no longer seems to drop an octave or change colour.
- **Winds play legato:** Curlew plays one note at a time like a wind player, so a note played while another is held slurs to it without a new attack, and the held note comes back when you let go (Play: Legato; choose Poly for chords).
- **Starling's Unison sounds like a piano going out of tune:** each key drifts its own way instead of every note chorusing alike.
- **Starling, Nightingale, Curlew, Bittern and Woodpecker each have a page of their own**, in the same one-screen layout as the other instruments: the instrument drawn live on top, its own knobs under it, then tone and space; on a phone, swipe the three panels under the picture. Try these:
  - **Nightingale:** drag the picture sideways to move the bow toward the bridge or over the fingerboard, and up to press harder; watch the string move under it as you play.
  - **Curlew:** drag the picture up and down for the breath and watch the breath column and the bore's standing wave.
  - **Bittern:** pick a registration or tap the stop pills to draw stops, division by division (drag one up and down for its level), watch the drawn ranks glow as you play, and try Hall, Loft and Dry.
  - **Woodpecker:** switch between marimba, vibes, chimes and timpani, and drag up and down for a harder mallet; the woodpecker pecks the bar you play.
  - **Starling:** play and watch the hammers rise and the dampers lift with the pedal; drag up and down for a harder hammer.
### New
- **Rook, drums that sound different by kind:** three cards over the pads (Synth, Produced, Acoustic) switch the whole kit to that kind's best kit, and a new Rook opens on a realistic, dry studio rock and pop kit: synthesized drum heads with real recorded sticks, shells, snare wires, hi-hat and cymbals (Karoryfer's CC0 kits). A Randomness knob sets how far the dice move a pad, and a randomized pad stays its type. Presets come in categories, the best kits first.

## 1.1.3-alpha.2 (2026-11-25)

Realistic instruments, part two: tuned percussion.

### New
- **Woodpecker, tuned percussion:** marimba, xylophone, glockenspiel, vibraphone, tubular bells and timpani, each with its real mallet stroke (VCSL, CC0) flowing into a ringing bar, tube or drum measured from the same recordings, in tune at A440. Listen for the stroke handing over to the ring with no dip or bump, the marimba's warm tube (the Resonator knob), the vibraphone's motor shimmer and damper pedal, and a brighter tone as you raise Mallet hardness. 15 presets.
- **Starling's classical guitar and harp:** a nylon-string classical guitar (FreePats, CC0) and a concert pedal harp (VCSL, CC0) under Starling's Model, each the real instrument's pluck flowing into a modelled string measured from the same recordings, in tune at A440. Listen for the pluck handing over to the ringing string with no dip or bump, the harp's long ring (Let ring) against the guitar's stopped strings, brighter and thinner as you move Pluck position towards the bridge, the nail's snap on Finger / nail, and Palm mute. 15 presets. No steel-string guitar yet.

### Fixed
- **Knobs and effects answer your finger again.** On 1.1.3-alpha.1 a phone's page scroll took most drags on a knob: holding a knob and dragging up or down scrolled the page instead (on every effect page), the "Up and down" setting never turned a knob on a scrolling page, and a sideways drag on an instrument's knob could swipe to the next panel. The knobs and visuals now use the phone's own touch distance, so a sideways drag turns a knob at once, a quarter-second hold then any direction turns it (also after a long hold), and only a quick up-and-down swipe scrolls the page. Swipe an instrument's panels from anywhere but a knob face. A fast sideways start near a modulated knob's centre no longer changes its modulation amount instead of the knob, and the sampler's panel buttons no longer run off a phone's screen.
- The MIDI effects (Hop, Clutch, Perch, Mock, Ruffle) are out of the device library for now: added to an effect chain they did nothing. They come back with their own place on a track.

### Known issues
- Some knobs on the new instruments still move without changing the sound (Starling's Resonance, Sympathy, Touch and Noise, and its Upright and Felt still close to the grand; a few on Nightingale, Curlew, Bittern and Woodpecker). Fixed in 1.1.3-alpha.3.
- The MIDI effects (Hop, Clutch, Perch, Mock, Ruffle) are out of the device library for now: on an effect chain they did nothing. They come back with MIDI routing.


## 1.1.3-alpha.1 (2026-11-24)

Realistic instruments, part one: a piano, bowed strings, winds and a cathedral organ that sound like the real thing.

### New
- **Starling, a grand piano:** modelled strings with a real grand's recorded attack, key and pedal noises (the Salamander Grand Piano by Alexander Holm, CC-BY 3.0), tuned like that piano. Grand, Upright and Felt; 12 presets. Its recordings load only while a track uses it.
- **Nightingale, bowed strings:** violin, viola, cello and double bass. The bow now stays in the sweet spot at any loudness, so notes start cleanly and never jump to the octave; the bow noise is subtle; each instrument has a body measured from real recordings (VSCO 2, CC0). 12 presets.
- **Curlew, winds:** flute, clarinet, saxophone, trumpet, trombone and French horn, without the click that made the flute sound like a piano; brass that holds its notes; bodies measured from real recordings. 12 presets.
- **Bittern, a cathedral pipe organ:** 13 stops from a deep 32' to a sparkling mixture and a trumpet, each rank alive with its own tuning and the chiff of real pipes, a living wind, a tremulant and a swell box on the mod wheel, in a cathedral that rings for seconds (turn Space down for the organ loft). 12 registrations.

### Changed
- The wavetable synth is now called **Kestrel** (it was Raven).
- More devices have new names (search still finds the old ones): the ducker is **Swoop** (was Duck), the transient shaper **Stoop** (was Swoop), pitch correction **Chirp** (was Lark), note echo **Mock** (was Ricochet), the formant filter **Coo** (was Syrinx), the limiter **Hover** (was Canopy), the meters **Spot** (was Lookout), the convolver **Call** (was Hollow), the spectral effect **Molt** (was Iris), multiband dynamics **Puff** (was Pinion) and the trance gate **Blink** (was Strobe).
- The new piano, strings and winds open dry (no room): add Space or your own reverb. The organ opens in its cathedral.
- **Knobs turn with a sideways drag**, so swiping up and down over a device page scrolls it. Hold a knob first for fine moves. Prefer the old up-and-down drag? Settings › Haptics and menus › Knobs turn with.
- While a song plays, the screen runs at 60 Hz to leave the phone's power to the audio.

### Known issues
- The new instruments use the plain knob page until their own pages are designed.
- Curlew: the flute's top C, the trombone's low E and the horn's lowest notes don't sound reliably yet, and the sax can jump to its octave on C#4.

## 1.1.2-alpha.1 (2026-11-24)

Realism: Timber's instruments and Rook's drums are now simulated, the way the real instruments work, mechanical noises and all.

### New
- **Timber, Simulated mode** for every instrument (old projects keep their Classic sound):
  - **Piano:** a simulated felt hammer striking stiff strings, a shared soundboard, sympathetic resonance, the bass notes' pitch glide, and the mechanical noises (hammer thump, keybed, dampers, pedal), subtle by default with a Noise knob. Checked against measurements of a real grand. New pianos open Simulated.
  - **Flute** (jet and breath), **clarinet and sax** (reed and tonguing), **brass** (lips, brightening when loud), **bowed strings** (bow friction), **plucked strings** (fret buzz, slide noise), **mallets and electric piano** (real contact), **organ** (key-contact click).
  - Eco, Normal and High quality.
- **Rook, three kinds of kit:**
  - **Synth:** a whole kit from one seed and a style.
  - **Produced:** EDM-ready kicks in three layers, tune the kit to your key, finishing chains, loudness match.
  - **Acoustic:** a new simulated drum kit: real drum pieces that keep ringing, rimshots, flams, rolls, brushes, snare wires that buzz with the kick, cymbals, a pedal hi-hat, close and overhead mics with bleed. Pads follow General MIDI, Roland V-Drums or Alesis layouts.
  - A **Build a kit** card to make any of them in a few taps.

### Changed
- The new instruments were optimised to fit their CPU budgets.
- **Steadier playback on phones:** C.A.W now lets Android manage the CPU clock and heat instead of fighting it. The output buffer grows by itself after a dropout (Find the smallest stable buffer is on by default).
- **Load never stops playback:** when the phone can't keep up, C.A.W mutes tracks one at a time but always keeps one playing, and a stream the system stops is reopened within a second.
- The smart-freeze suggestion now appears only after real dropouts, never on the CPU figure alone.
- The Benchmark plays every instrument and effect, with each model and variant, under the names the app shows.

### For contributors
- Engine C API 46: `caw_drums_kit_build`, `caw_drums_kit_tool`.
- `caw_audio_status` reports the stream's path (`mmap`, `fast`, `normal`), buffer, burst and capacity; the load stabilizer is off unless `CAW_LOAD_STABILIZER=1`; `caw_audio_set_thermal` no longer acts.

## 1.1.1-alpha.1 (2026-11-20)

Fixes after 1.1.0: smoother playback, a cooler phone, older Flagship sounds back as they were, and new glitch modes in Bits.

### Fixed
- **Spikes while playing, opening menus or with a device open:** device pages no longer redraw the screen nonstop (an open page drew about 120 frames a second even when stopped; now none when stopped, and device animations run at up to 60 frames a second). Device pictures, menus, the loader and the Benchmark screen redraw only what changes.
- **Older Flagship patches with echoes:** 1.1.0 added new filter types, wavetables and warps, so an LFO or envelope on an old patch could reach the new comb and phaser filters. Old patches now play exactly as in 1.0.9; modulation on a new choice still reaches the whole list.
- Lark's "Edit pitch…" button no longer overflows a narrow phone screen.

### Changed
- **Cooler phone:** the playback stabilizer now works only as hard as needed and backs off as the phone warms up.
- **The Benchmark measures real-world performance:** no cool-down pauses, and the numbers shown are the measured ones, heat included.

### New
- **Bits · Bitwise:** new glitch operations beside bit shift: OR, rotate, reverse, freeze, seeded bit flips, and combining with the key track or a delayed copy of itself, with smoothing, a gate and mix so it stays musical.

### For contributors
- Engine C API 45: `caw_audio_set_thermal`.

## 1.1.0-alpha.1 (2026-11-20)

The effects and instruments suite: new effects, four new and reworked instruments, and a little bird in everything. Every device now has a crow-family name with a plain subtitle (Talon · Compressor, Plume · EQ), and a plain search still finds it ("EQ", "compressor", "autotune").

### New
- **Instruments:**
  - **Timber · Acoustic:** physically modelled piano, electric piano, organ, plucked and bowed strings, mallets and winds, all synthesised (no samples).
  - **Flock · Granular:** a grain cloud over your sample or a built-in tone, drawn as a flock.
  - **Raven · Flagship** gains FM, ring, AM and sync between oscillators, spectral and additive warps, new filters, a fourth LFO and 8 macros.
  - **Magpie · Sampler:** drop a sample and play it across the keys, slice it, stretch it, or record a multisample.
  - **Rook · Drums:** every setting now does something or says what turns it on, with FM, physical and texture layers, per-pad effects, groove (swing, humanize, accent, flam) and 16 new kits.
  - Every instrument uses Raven's one-screen layout.
- **Effects:**
  - the Compressor splits into **Talon** (Down, Up, Dynamics, Bus), **Hatch** (Gate, Expand, Pedal gate) and **Duck** (Duck, Level, Carve);
  - new modes: dynamic, mid/side, Match and linear-phase EQ; Wah; Tape, Reverse and Multi-tap delays; Room, Plate, Spring, Gated and Reverse reverbs; Amp, Pedal and Bands drive; Bitwise; Cab; Harmonizer and Octaver;
  - new effects: **Lark** (pitch correction, plus a pitch editor for a recorded voice: drag each sung note), **Glint** (exciter), **Mimic** (vocoder), **Meters**, **Preen** (denoise, de-hum, de-reverb), **Hush** (de-click, de-plosive, breath), Lo-fi and Phase align;
  - MIDI effects: Hop, Clutch, Perch, Ricochet and Ruffle;
  - the AutoStacc pack: Murmur, Peck, Bend and Iris.
- **Around the effects:**
  - a sidechain filter (high-pass, low-pass and Listen) on every keyed effect;
  - a loudness target on the Limiter;
  - CPU and latency in each device's header;
  - while a track is armed, heavy effects play a near-zero-delay version, and the full one plays back and exports;
  - at least 8 presets per effect, tagged by purpose, with purpose chips, chain templates (guitar, vocal, podcast, drum bus, master) and project templates (guitar recording, podcast, beat, sound design);
  - a "?" field guide in every device, and **Happy accident**, which nudges a sound a small random step (one undo).
- **The look:** bird icons for each family, a crow in empty places and on the loader, a quill for the modulation handle, and themes named Raven, Jackdaw, Magpie and Jay. New projects get generated names (Settings can turn that off), and each project card shows time spent, bars, tracks and the last export. There may also be a few surprises.

### Changed
- **Steadier live playback on phones:** the load stabilizer from 1.0.9 now follows your Buffer mode, not the mode Android grants, so it runs on phones that refuse a low-latency stream (the Galaxy S22+ at its 960–1024-frame buffers). Battery still turns it off.
- **The screen stays on while a Benchmark runs.**
- Themes: Neon becomes Raven and Flat becomes Jackdaw; Dusk and Dawn move to Jackdaw and Jay, Amber to Magpie. Saved settings move over by themselves.

### For contributors
- Engine C API 44 (from 43): MIDI effects (41), the pitch clip editor (42), the sampler's tools (43) and per-slot cost and armed versions (44).

That's the flock for this one.

## 1.0.9-alpha.1 (2026-11-19)

The performance release: steadier live playback on phones, a fairer Benchmark, and cheaper effects.

### Changed
- **Steadier playback on phones that won't speed up the audio core:** some phones (the Galaxy S22+ among them) ignore Android's request to keep the audio core fast, so it dropped to its slowest speed and playback spiked. While something plays, C.A.W now keeps that core busy enough to stay fast. It costs a little more battery while playing, and none while stopped or in the background. The Battery buffer mode turns it off.
- **Cheaper effects, same sound:**
  - the EQ costs up to 70 % less when its settings aren't moving;
  - the Compressor costs about 40 % less;
  - a typical 8-track song does about 5 % less work in total.

  Every render is bit-for-bit the same.
- **No stuck notes:** a flood of MIDI controller messages can no longer push out a note-off. Releases have their own reserved room, and repeated controller moves merge.
- **No stutter the first time a plug-in plays:** a plug-in's code is loaded into memory before playback starts.
- **Bigger projects:** routes per track and modulators or links per project now grow with the project. Very heavy modulation shows a CPU warning instead of being refused.
- **Ratchets up to 64 per step** (from 8).
- **Fixed:** an EQ band that changed type or channel while no knob moved could stay silent.
- **A fairer Benchmark:** it warms up first, runs the coolest tests first, pauses to let the phone cool after heavy ones, and records each test's heat, clock speed and spikes. Results are also shown as if the phone ran at full speed, so a warm phone doesn't look like a slower app.

### For contributors
- **The brand and trademark policy** ([TRADEMARKS.md](https://github.com/Kmandevr/C.A.W/blob/Main/TRADEMARKS.md)): the code stays Apache 2.0; the C.A.W and AutoStacc names, logos and brand art belong to AutoStacc.

## 1.0.8-alpha.1 (2026-11-19)

The effects release: fewer, better effects, each with a page you can play like an instrument, and a redesigned Flagship.

### New
- **One effect per job:** the overlapping effects are merged into one effect each, with modes:
  - Compressor (Down, Dynamics, Gate, Shape, Duck)
  - Limiter
  - Transient
  - Drive
  - Bit distortion
  - EQ (Bands, Graphic, DJ, Tilt)
  - Filter
  - Utility/Stereo
  - Chorus/Flanger
  - Phaser
  - Tremolo/Pan
  - Delay
  - Reverb
  - Pitch/Shift

  Pick the mode from the cards at the top of the effect. Old projects open with the matching effect and mode and sound the same.
- **A new page for every merged effect:** the visual shows what the effect is doing and takes the big drags, such as an EQ band, the filter's cutoff, a compressor's threshold or the delay's echoes. Knobs handle the fine work.
- **Duck:** a new Compressor mode that turns one track down when another plays, or levels its own input. It detects by RMS, Peak or true peak (ISP) and has 9 presets, such as "Kick duck bass" and "Voice over music".
- **A tidier FX chain:** each effect folds to one row with its power, name, a live level and Mix. Open as many as you like, or use Collapse all.
- **Every effect's header and footer:**
  - preset arrows, search and ★ favourites;
  - A/B compare (hold to copy A to B);
  - a ⋯ menu: copy and paste settings, randomize with an amount, this effect's undo history, and reset;
  - an output meter with a clip light, plus Mix and Output.
- **Auto gain:** the ear icon matches an effect's loudness to what goes in, so you judge it by ear and not by level. It is off by default and can be switched on per effect (Settings › Sound sets it for new effects). It plays in a render only when you switch it on.
- **Hold any knob** to type a value, automate it, MIDI-learn it, reset it, or **React to…** another track: that track's loudness or notes move the knob.
- **Preset preview:** turn on Preview in the preset browser and tap through presets while your loop plays. Cancel puts everything back.
- **Flagship on one screen:**
  - On a tablet, a desktop or a phone held sideways: the three oscillators, both filters with a series/parallel switch, the effects and the modulation together.
  - On a phone held upright: three panels to swipe, Oscillators, Filters and Modulation.
  - Drag a modulation source onto any knob, across panels too.
  - Init, Random patch with an amount, oscillator copy and paste, a keyboard strip, and What's modulating?

### Changed
- **Projects saved by this version** that use a merged effect, a mode or a rack need 1.0.8 or later to open.
- **Changing an effect's mode** resets the settings that mean something different in the new mode, along with their automation, modulation and MIDI mappings. One undo brings them all back.

## 1.0.7-alpha.1 (2026-11-18)

The safety release: C.A.W now checks every plug-in before it runs and tells you, in plain words, what it can do.

### New
- **A safety check before any plug-in runs:** every native plug-in is scanned before it is loaded, so nothing in it runs until the check is done. It looks for what the plug-in could do: use the internet, read or write files, start other programs, load more code, run background threads and more.
- **Plug-ins declare what they need:** a C.A.W plug-in that does more than make sound must say so, with a reason in plain words. One that does something it didn't declare is blocked, and C.A.W tells you why.
- **See what a plug-in can do before you trust it:** the trust sheet lists each thing the plug-in can do, the risk, and why an honest plug-in might need it. A blocked plug-in can't be trusted by mistake.
- **Needs, on the Plug-in page:** declare what your own plug-in needs (internet, files, threads…) with a reason, and for the internet the sites it talks to. C.A.W writes it into the plug-in for you.

### Changed
- **Plug-ins built before this version** keep working, with a warning, until you rebuild or update them. Rebuild them with their needs declared to clear it.

## 1.0.6-alpha.1 (2026-11-18)

The usability release: smooth zooming, a tidier Settings, choosing your real speaker, headphones and microphone, and latency that stays where you set it.

### New
- **Choose your output and input device on Android:**
  - outputs: the phone speaker, wired headphones, Bluetooth and USB;
  - inputs: the phone's microphones, a headset's and USB.
  - Your choice is remembered and used again when the device reconnects.
  - The line under each drop-down says which device is actually in use.
- **Pause when unplugged:** playback stops when your headphones or Bluetooth disconnect, before the speaker plays (Settings › Sound › Audio devices, on by default).
- **Safety limiter:** a gentle limiter on what you hear protects your ears and speakers. It never touches your exports (Settings › Sound › Quality and buffer, on by default).
- **Mono check:** hear your mix in mono to check what cancels. It is for listening only; exports stay stereo.
- **Keep the screen awake:** Off, while playing or recording, or always (Settings › App › Performance).
- **New-track defaults:** the instrument a new MIDI track plays when you record, track colours (the next one, or one per kind) and names (kind and number, or the instrument's name), plus whether a new audio track hears its input (Off, Auto or On).
- **Record mode in Settings:** Takes, Overdub or Replace, the same choice as Record's long-press.
- **Remember zoom per project:** each project reopens at its zoom and scroll position.
- **Left-handed layout:** the transport and the side rail are mirrored, Play and Record on the left.
- **Find the smallest stable buffer** (Android): a switch for the automatic buffer size, off by default.

### Fixed
- **Latency you measure or type** no longer counts the system's latency twice:
  - **Tap along** keeps the figure your taps found, also on Bluetooth headphones whose delay settles after they connect;
  - **the loopback test** splits the round trip correctly, so recordings land where you played;
  - **a typed latency**, for the output or the input, stays what you typed.
- **Zooming** in Arrange is smooth: text, clip names and the ruler keep their size instead of stretching and then jumping, nothing snaps when you lift your fingers, and the beat under your fingers stays under them. The zoom buttons and the mouse wheel glide too, and grid lines and ruler numbers fade in and out.
- **Editing feels quicker:** selecting or changing a clip or track redraws only what changed.
- **Automate from a device page** on a phone now closes the page and shows you the lane.

### Improved
- **A tidier Settings:** five sections in the order you use them (Sound, Editing, Appearance and feel, Projects and export, App), each a set of glass cards that keep related settings together. Rarer settings sit under each card's **More**; search still finds every setting and opens its card. Each setting now lives in one place: the two recording offsets sit together as **Audio take offset** and **MIDI note offset**, and the Privacy Policy, Terms and Send feedback appear once.
- **Take lanes** can be resized by dragging their edge, like automation lanes.
- **Bounce to audio** is in an audio clip's own menu.
- **Latency learns from audio takes too:** when you record audio with the click on, C.A.W finds where your notes start and how far they land from the beat. After a few takes that agree, the latency card suggests a correction. It never changes anything until you tap **Apply**.

## 1.0.5-alpha.2 (2026-11-18)

A hotfix: smoother scrolling, the playhead in time with the sound, a smoother start, and fixes that made the app hard to use.

### Fixed
- **Scrolling in Arrange:**
  - no more hitch every couple of screens;
  - no slowdown near the end of the song.
- **The playhead and meters** move evenly and match what you hear. They no longer step every few seconds or lag a frame behind.
- **Automatic latency** no longer over-estimates on Bluetooth headphones. A saved offset was being counted twice, and the engine counted its whole buffer rather than what was queued. The Latency page now shows the breakdown: system, buffer and your offset.
- **Automation points can be dragged** with a finger, in time and value, instead of the timeline scrolling.
- **The Automation tab** shows and edits the same lanes as the ones under the track, including effect and instrument parameters.
- **Settings:** a long choice such as an audio device's name no longer squeezes its title into one letter per line.
- **The startup animation** runs smoothly. The app now loads in the background and builds only when the animation is done.
- **The loading steps** tick only when their work is done, with real counts ("Loading C++ components 2/5").

### Improved
- **Latency slider:** a dot sweeps to a line and flashes on each click, so you can line the flash up with the sound. With the song stopped, it plays its own click loop.
- **Bluetooth:** **Best quality** explains how the phone and headphones choose their codec and sample rate, and opens Developer options for you.
- **Engine diagnostics** shows the audio clock while playing (the real rate, late callbacks, dropouts and the microphone's stream), with a Copy button.

## 1.0.5-alpha.1 (2026-11-17)

Recording, editing and timing: comping, freeze and bounce, better automation, a sample library, and snappier playback.

### New
- **Comping:** recorded takes open as lanes under the track. Swipe across a lane to use that part, double tap to hear a take, and **Flatten** to turn the comp into ordinary clips. Audio joins get a short crossfade.
- **A take per loop pass:** each pass of a loop recording becomes its own take, MIDI and audio.
- **Record just works:** with nothing armed, Record picks or makes the right track (a MIDI track when a keyboard is connected, otherwise an audio track for the microphone), counts in and records.
- **Freeze and bounce:**
  - **Freeze** a track to save CPU. It shows a snowflake, and editing it asks to unfreeze first.
  - **Bounce to audio** works on a track or a clip selection.
- **Consolidate:** join selected clips into one, from the clip selection's hold menu.
- **Automation:**
  - Lanes can be resized.
  - Draw with Select, Pencil, Line, Shape (sine, triangle, saw, square, random) or Eraser.
  - Curved segments (slow, fast, S-curve, step).
  - Box-select points to move, scale and tilt them, and copy and paste them.
- **Automate from any knob:** hold a knob, fader or slider and choose **Automate**.
- **An easier way to add a lane:** a searchable picker with your recent parameters at the top.
- **Linked sample folders:** link your sample folders once in Files › Samples. Files stay where they are, nothing is copied, and a moved file can be found again.
- **Sample browser:**
  - tap previews; double tap adds the sample where it fits;
  - waveforms with scrubbing;
  - previews in time with the song;
  - auto-play of the next sample;
  - preview through the track's effects.
- **Automatic BPM, key and type** from the file's tags, its name or the audio itself, as filters you can sort by.
- **Latency slider:** hold Record, then **Latency…**, and drag the slider while the song plays until the playback lines up. It's saved for each device.
- **Projects:** the project menu shows your 3 most recent projects and **All projects…**.
- **Startup:** the startup animation plays to its end. Turn that off in Settings › Feel.

### Improved
- **Clips are stored as MIDI,** which is more precise and holds bends up to ±96 semitones. A project saved by 1.0.5 can't be opened by older versions.
- **Playback looks on time:** the playhead, meters and highlights now match what you hear, leaning slightly early rather than late.
- **Automatic latency:**
  - it is remembered per device and re-checked when the device changes;
  - the loopback test runs 5 times and refuses an unreliable result;
  - after a few late or early MIDI takes, it suggests a correction.
- **Bluetooth:**
  - C.A.W asks Android for its low-latency treatment of the audio;
  - the latency screen explains how to get the lowest delay, with a shortcut to Bluetooth settings.
- **The performance hint** that asks Android to keep the CPU fast for audio retries if Android refuses it at first.
- **Benchmark:**
  - a test you leave the app during is run again when you come back;
  - the track test stops cleanly at the engine's limit.

### Fixed
- **Notes started mid-way now play,** including their bends, when playback starts inside them.
- **Bends past an octave:** the old limit is gone.
- **Piano roll:** the shading starts at the clip's real end.
- **Repeats:** a repeat that runs past a clip's end is cut at the end.
- **Piano roll taps:** notes land where you tap, the tools respond every time, and a tap no longer stacks a duplicate note.
- **The CPU meter** no longer spikes when playback starts on Bluetooth.

## 1.0.4-alpha.1 (2026-11-14)

Audio editing: stretching, pitch, the sample editor and slicing.

### New
- **Stretch audio clips:** drag the small notch in an audio clip's top corner to stretch it, from ¼× to 4×. The length and ratio show while you drag. Dragging the edges still trims.
- **Follows tempo:** an audio clip can follow the song's tempo, including tempo changes and ramps. Its own tempo is detected when you import it; type it in or tap **Detect** to change it.
- **Pitch** in semitones and cents, without changing the clip's length.
- **High-quality stretching** with Signalsmith Stretch (MIT-licensed), live while the song plays. Up to 8 clips per track use it at once; any others use the lighter stretcher.
- **Sample editor** at the top of an audio clip's tab. Double tap a clip, or tap an audio file in Files.
  - The waveform has handles for trimming, fades (with a curve shape) and loop points.
  - The tool row has Normalise, Reverse, Gain and Trim (cuts the silence off both ends).
  - Edits never change the original file, and each is one undo step.
- **Slice to MIDI:** set the sensitivity and watch the cut lines move. **Make MIDI track** puts the slices on drum pads (up to 16) or the sampler, with a MIDI clip that plays them at their original times.

### Improved
- **Long songs:** clips far into a long song are drawn in exactly the right place.
- **Tempo changes:** audio clips are drawn at their true width when the tempo changes.
- **Repeatable stretching:** stretched audio sounds the same every time it plays, and on every device.

## 1.0.3-alpha.1 (2026-11-14)

Song timing: tempo changes, time signatures, sections and markers.

### New
- **Tempo lane:** a lane under the ruler for tempo changes, stepped or ramped. Drag a point up or down; hold it for Stepped, Ramped, Set tempo… or Delete. It appears once a song has a tempo change.
- **Time signature changes:** set from the ruler's hold menu, shown as flags in the ruler (3/4, 6/8…). Bar numbers, the grid, the piano roll and the transport's bar.beat follow them.
- **Sections:** coloured, named blocks above the ruler (Intro, Verse, Chorus…). Tap to jump, double tap to loop, hold for Rename, Colour, Copy or Delete, hold and move to move. Moving, copying or deleting a section takes its clips, automation and tempo changes with it, as one undo step.
- **Markers:** named flags in the section bar.
- **Count-in:** counts whole bars of the time signature where playback starts.

### Improved
- **Everything time-based follows tempo changes:** notes, loops, automation, the metronome (it clicks each note of the signature, accenting the first of the bar), tempo-synced delays, choruses and LFOs, audio clips, recording, export and stems.
- **MIDI import and export** carry tempo changes and time signatures. MIDI can't store a ramp, so ramps are written as small steps.
- **Same sound everywhere:** tempo ramps compute identically on Android, Windows and Linux.
- **Old projects** open unchanged, as one tempo and time signature. Their loop regions become sections.

### Known limits
- **Audio clips** are drawn at the song's starting tempo until audio stretching arrives in 1.0.4.

## 1.0.2-alpha.1 (2026-11-13)

Benchmark and diagnostics.

### New
- **A full-coverage Benchmark:** about 30 test projects, from an empty project to everything at once. They cover instruments, every effect, folder routing, sends, automation, modulation, many notes starting at once, sample streaming and audio clips.
- **Where the time goes:** the results open on a verdict ("~N tracks · voices · biggest cost") and then a bar per part of the engine: mixing, routing, sends, automation, voices, samples, metering, audio input/output, the parallel mixer, the master chain and your devices. Tap a bar to see its numbers, the projects where it mattered and tips.
- **Plug-in benchmark:** a Benchmark button in the C++ Builder, and your plug-ins listed in Settings › Performance › Benchmark.
  - It checks your own (or Trusted) C++ plug-ins for slowdowns at silence (denormals), cost per voice, how cost grows with block size and sample rate, and the cost of parameter changes.
  - Mark parts of your code with `CAW_PROFILE_SCOPE("name")` to see which part is slow.
  - A plug-in that freezes fails the run instead of hanging the app.
- **What's new:** this changelog, in Settings › About and beta. It's also shown once after each update and used for each GitHub release's notes.
- **Display modes:** in Engine diagnostics, everything your phone reports about its screen, with a Copy button.

### Improved
- **Windows:** the engine is built with Clang. It's 12–17% faster on songs and about 45% faster on heavy Flagship patches.
- **Anonymous telemetry:** it now includes which kind of CPU core the audio ran on, and whether Android's performance hint was on.
- **Frame-rate row:** it says exactly why the screen is capped, if it is: Lightweight, battery saver, Samsung's Standard motion smoothness, or heat.

### Fixed
- **120 Hz screens:** they could be held at 60 Hz. Screens that list 120 Hz only as an alternative rate, such as the Galaxy S22+, now get 120 Hz in Auto.
- **Blocked plug-ins:** a plug-in you Block or stop trusting can no longer be benchmarked.

## 1.0.1-alpha.1 (2026-11-13)

The polish release.

### New
- **Flagship synth, Fold mode:** each oscillator can fold its unison stack per copy (the sound so far, the default) or as a whole stack, a grittier texture that is also about 30% lighter on the CPU.
- **Benchmark:**
  - It measures what the app really does: the parallel mixer, a warm-up, and the first moment after Play reported on its own.
  - Live runs at your playing buffer and at Low latency.
  - A real-time 2-minute heat test with the phone's thermal status.
  - Costs per test project.

### Improved
- **Flagship synth:**
  - About 8% faster with no change to the sound in the default mode.
  - High folded notes stay clean, because they use the higher-quality fold.
  - A faster drive.
- **Every screen fits** on small phones, with large system text, on tablets and on desktop. Nothing sits under the navigation bar any more, and labels are no longer cut off.
- **Parallel mixer:** it falls back to the normal mixer when it would miss more audio deadlines than the normal mixer would.

### Fixed
- **Low latency and recording:** they now use the phone's small audio blocks instead of 40 ms ones, which removes extra delay and dropouts.
- **Switching headphones or Bluetooth while playing:**
  - The device settings are read again.
  - A fixed-size buffer reopens.
  - Recordings stay aligned.
- **The update prompt** could lose its text on small phones.
- **Light themes:** the status and navigation bar icons were invisible.
- **The built-in Privacy Policy** now states the minimum age of 16.
- **The About line** now shows the open alpha notice.
- **Windows:** a small update now keeps the app's start-up arguments.

## 1.0.0-alpha.1 (2026-11-13)

The first open alpha.

### New
- **Startup screen** with the version and the open alpha notice.
- **Updates from GitHub Releases:**
  - Never forced: Update, Not now or Don't ask again.
  - Update now, and installing another version, in Settings.
  - Stable, Beta and Every change channels.
  - Opt-in automatic updates (Off, Patches, Minor, All).
  - Smaller downloads that only fetch what changed.
- **Benchmark** in Settings › Performance: a Quick or Full run of the engine on your device. It stops when the phone gets hot or battery saver is on, and you can share or save the results. Each run is sent as anonymous telemetry when telemetry is on.
- **Music video, round 2:**
  - Export at 24, 30 or 60 fps, with quality presets and draft renders.
  - A tabbed layout.
  - Text and images.
  - Transitions, camera moves and beat presets.
  - Renders that run in the background while you keep working.
- **Anonymous telemetry and feedback**, with a first-run privacy page, My data and Send feedback.
- **Projects:** select mode, folders, project details, and mass delete you can undo.
- **Background playback** on Android, with a notification and a battery setting hint.

### Improved
- **Engine speed:**
  - A parallel mixer for heavy projects.
  - The first moment after Play costs no more than the rest.
  - Many smaller optimisations.
- **Bluetooth audio:** fixed-size blocks at the device, and overloaded layers come back on their own.
- **Frame rate:** up to 240 fps, with Auto and caps (Lightweight 60, Minimal 30).
- **Piano roll:** a cursor and a ruler loop like the arranger's.
- **Gestures:** tap selects, double tap does the quick action, hold opens the menu, and hold-and-move moves.

### Fixed
- **Dropouts:** with the microphone input open, playback no longer waits on the microphone.
- **Music video renders:** they no longer fail with three or more tracks playing.
- **Saves:** fixed races between saves of the same file.
