# AcuLux

A Mac mini's screen in a window on a MacBook: 5K HiDPI 1:1 over a Thunderbolt cable, with Wi-Fi as the fallback. `acu-server` on the mini creates a virtual display and streams it (hardware HEVC over Wi-Fi, ProRes over the Thunderbolt Bridge); `acu-client` on the MacBook decodes it, shows it and sends keyboard and pointer input back.

## Why

One 5K display and two Macs: a MacBook you sit at and a Mac mini that keeps working next to it, running builds, agents or local services. Moving the display cable between them gets old. AcuLux leaves the display on the MacBook and shows the mini's screen in a window there, sharp enough to read console output all day: the priority is crisp text, then latency, then frame rate. The mini needs no monitor and no dummy plug.

What it is not:

- not remote access over the internet: the server serves only private and link-local addresses;
- not encrypted: video and input cross your network in the clear;
- no audio, and no clipboard sync (the client can paste plain text on the mini, off by default);
- nothing before login: the FileVault and login screens need a keyboard on the mini;
- not for the Mac App Store.

## Set it up through your agent

Give your coding agent this text, on the Mac mini and again on the MacBook:

> Clone https://github.com/venus-8/aculux-oss and read `README.md` and `llms.txt`. Check that this Mac runs macOS 27.3 or newer on Apple silicon and has a Swift 6.4 toolchain. Build with `swift build -c release`. This Mac is the [Mac mini / MacBook], so the program to run is [`acu-server` / `acu-client`], without arguments. Before running it, tell me which permissions macOS will ask for. If I want an app instead of a bare binary, assemble and sign a bundle as the README describes, with my own signing identity.

Only a person can do the rest:

- allow the permissions below in System Settings;
- in the server window, turn on **Require pairing code** unless every device on your network may control the mini, then type the code on the MacBook;
- create a signing identity if you want signed app bundles.

## Network and security

Out of the box the server lets any Mac on the local network connect and control the mini. **Require pairing code** in the server window makes a new Mac type a code once. A server started with command-line flags has no authentication at all. In every mode the stream and the input are unencrypted, so use it on a network you trust or over the Thunderbolt cable.

## Requirements

- macOS 27.3 or newer on both ends
- Apple silicon on both ends
- A Swift 6.4 toolchain (Xcode or the Command Line Tools) to build

The server uses the private API `CGVirtualDisplay`, so the app cannot go to the Mac App Store and a macOS update can break it.

## Build

```sh
swift build -c release
```

The products are in the directory that `swift build -c release --show-bin-path` prints: run `acu-server` on the mini and `acu-client` on the MacBook. `acu-testpattern` is a window used in testing.

A plain build is not an app bundle and has no signature. macOS then ties privacy permissions to the terminal that started it, the About panel shows no version, and the features that need a team signature stay off. To get apps, assemble a bundle per product around the binary with the matching `Resources/*Info.plist` and iconset, and sign it with your own identity.

## Permissions

- Server: Screen Recording, Local Network, and Accessibility for keyboard and pointer input.
- Client: Local Network; Accessibility is optional, for system shortcuts.

## Dictation

The client accepts dictated text from [Hen](https://github.com/venus-8/hen-oss) and types it on the mini. Both apps must be signed by the same team.

## Tests

```sh
bun test scripts
```

This covers the log summary tool. The binaries also carry checks of their own that open no window, for example:

```sh
swift run acu-server --input-wire-check
```

## More

[llms.txt](llms.txt) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Code of conduct](CODE_OF_CONDUCT.md) · [License](LICENSE)
