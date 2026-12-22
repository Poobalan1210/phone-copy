# Phone Copy

A small Mac app that copies files between an Android phone and a Mac over USB.

- Copies both ways, with buttons or by dragging to and from Finder
- List view, or a grid with photo thumbnails
- Copies several files at once, which helps most with many small files
- Skips files that are already copied, and never overwrites a different file
- Can be cancelled, or unplugged, and continued later

## Install

Needs macOS 14 or newer, Apple's command-line tools (`xcode-select --install`) and adb:

```bash
brew install android-platform-tools
```

```bash
native/build.sh --install
```

This puts `Phone Copy.app` in Applications. To remove it, drag it to the Trash.

On the phone, turn on USB debugging: tap **Build number** 7 times in Settings → About phone, then
turn on **USB debugging** in Developer options. Tap **Allow** when the phone asks about the computer.

## What's here

| Path | What it is |
|---|---|
| `native/Sources` | The Mac app, in Swift |
| `native/cli` | Command-line front end for the copy engine, used by the tests |
| `phonecopy`, `app.py`, `engine.py` | The earlier Python version: phone to Mac only, run with `./phonecopy` |
| `tests` | Tests that run against a simulated phone |

## Tests

```bash
native/build.sh --cli
```

```bash
PHONECOPY_CLI="$PWD/native/build/phonecopy-cli" python3 -m unittest discover tests
```
