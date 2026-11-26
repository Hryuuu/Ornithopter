# Ornithopter

A simple, free SSH, Telnet, and serial terminal client for macOS with a lightweight terminal-focused workflow and easy file transfers.

<img src="./Screenshots/main1.png" width="780">

## Install

TBD

## Features

### SSH

- Manage SSH server profiles with host, username, port, notes, and tags.
- Connect with password authentication, Keychain-stored passwords, or SSH key files.
- Use multiple terminal tabs and split views.
- Browse, create, rename, delete, copy, paste, upload, and download remote files and folders.
- Enable X11 forwarding with `-X` or trusted `-Y` mode per server. Requires XQuartz.
- Open supported text files with a configurable terminal editor.

### Telnet and raw TCP

- Connect to Telnet servers, with echo, terminal type, and window size negotiated automatically.
- Use raw TCP mode for device servers such as ser2net, with optional local echo.
- Choose what the Return key sends: CR+LF, CR+NUL, CR, or LF.

### Serial devices

- Connect to USB serial adapters and other `/dev/cu.*` devices.
- Set baud rate, data bits, parity, stop bits, and flow control.
- Send a break signal, and choose the Return key's line ending and local echo.

### General

- Add, reorder, and organize SSH, Telnet, and serial profiles in one list.
- Localized into 19 languages in addition to English.

## License

Ornithopter is released under the MIT License. See [LICENSE](LICENSE).

## Attribution

Ornithopter uses [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party license notices.

This project was developed with assistance from Codex and Claude and reviewed by H. Ryu.
