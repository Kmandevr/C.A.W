### New
- **Isolated for C++ components, and plug-in hosting in the app:** the Add sheet's Isolated button now works: the component runs in a separate helper program beside C.A.W, so a crash there can't take C.A.W down (it is not a sandbox). Stereo effects and generators only for now: an instrument chosen as Isolated fails to load and is asked about again next time.
  - Moving a component from Trusted to Isolated stops the in-process copy at once.
  - The Windows and Android apps now include CLAP and VST3 plug-in hosting in their engine. There is no screen to add a plug-in file to a track yet.
  - On Android, VST3 plug-ins can't load (VST3 has no Android format), and a plug-in made for desktop Linux won't open there; the app says why.
