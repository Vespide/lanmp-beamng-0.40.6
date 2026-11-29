# Contributing

Bug reports, translations and pull requests are welcome.

- Run `./build.sh` before sending a change: it runs the syntax checks and the off-game tests.
- Every on-screen text goes through `T('key', 'English text')` and its key must exist in the 13 files of
  `mod/locales/translations/`. Logs and comments are in English.
- Anything received from the network is untrusted: never pass it to code that could run it (see `safeConfig` in `core.lua`).
- Do not copy code from BeamMP or other mods unless its license allows it, and credit it in `NOTICE.md`.
- Contributions are distributed under the [bCDDL 1.1](LICENSE). Add your name to the header of the files you change.
