<div align="center">
  <img src="docs/images/icon.png" width="104" alt="Naru app icon">
  <h1>Naru · 나루</h1>
  <p><strong>Take your seat anywhere. Keep your workspace.</strong></p>
  <p>A native Windows Remote Desktop client for Mac<br>Apple Silicon · Metal · VideoToolbox · FreeRDP</p>
  <p><a href="README.md">한국어</a>　/　<strong>English</strong></p>
  <p><a href="#connect">Connect</a>　·　<a href="#workspace">Workspace</a>　·　<a href="#motion">Motion</a>　·　<a href="#keys">Shortcuts</a>　·　<a href="#lab">Measurements</a></p>
</div>

<p align="center">
  <a href="docs/images/hero.png"><img src="docs/images/session.gif" width="100%" alt="Naru session showing code on the left and moving waves on the right"></a>
  <br><sub>Live Naru session window · demo content streamed from a local RDP test server · <a href="docs/images/hero.png">Full resolution</a></sub>
</p>

On a laptop, let the remote desktop follow the size of your window. Back at your desk, put the editor on an external display and keep the terminal on your MacBook. Both displays belong to one Windows session.

Naru is built around the rhythm of writing code. When text scrolls or a window moves as a single block, Naru can shift the original pixels to keep the edges of letters sharp. Each connection has its own display, keyboard and performance settings.

> **Development preview**　This repository currently contains the product guide and demo assets. The installer and full source tree are not distributed here yet. This guide describes the development build.

<a id="connect"></a>
## 01　Connect

Use an **Apple Silicon Mac running macOS 14 or later** and a Windows PC configured to accept RDP connections. Frame interpolation requires a supported Mac running macOS 26 or later.

1. Open Naru and press <kbd>⌘</kbd> <kbd>L</kbd> to focus Quick Connect.
2. Enter an address. Press <kbd>Return</kbd> to connect once or <kbd>⌘</kbd> <kbd>Return</kbd> to save the connection first.
3. Verify any unfamiliar certificate against the intended host. Sign in and choose whether to store the password in macOS Keychain.
4. Move the pointer to the top edge to reveal the connection bar. Press <kbd>⌃</kbd> <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>F</kbd> to leave full screen.

| Address type | Example |
|---|---|
| Computer name | `studio-pc` |
| User and custom port | `dev@studio.example.com:3390` |
| Domain account | `LAB\dev@studio-pc` |
| IPv6 | `[2001:db8::24]:3389` |
| RDP link | `rdp://studio.example.com` |

Use <kbd>⌘</kbd> <kbd>O</kbd> to import a `.rdp` file or <kbd>⌘</kbd> <kbd>N</kbd> to set up a connection manually.

<a id="workspace"></a>
## 02　One session, multiple displays

<table>
<tr>
<td width="50%"><img src="docs/images/library.png" alt="The connection library in Korean"><br><strong>Library</strong><br>Search by host or account and keep frequently used PCs in Favorites.</td>
<td width="50%"><img src="docs/images/groups.png" alt="The Production group in dark mode"><br><strong>Groups and tags</strong><br>Separate production from development and find machines by shared traits such as GPU access.</td>
</tr>
</table>

<img align="right" src="docs/images/displays.png" width="42%" alt="Naru display picker with three screens">

**One window**　Resize the remote desktop with the window, or scale a fixed resolution to fit. Keep a local document beside a remote editor.

**Selected displays**　Choose which screens to use, their scale factors and whether each opens in a window or full screen. The notch area stays clear by default.

**All displays**　Map a remote monitor to every connected screen. The built-in panel and external displays can use different scale factors.

<br clear="all">

### Keyboard and sharing

Enable **Use Mac input method** to compose Korean text locally. For Windows-side input, choose dedicated Hangul and Hanja keys. Local escape shortcuts remain available while forwarding system shortcuts.

<details>
<summary><strong>View keyboard settings</strong></summary>

![Keyboard settings for Command, Korean input and system shortcuts](docs/images/keyboard.png)

</details>

| Feature | What to know |
|---|---|
| Clipboard | Text, images and files can move both ways. Clipboard and file transfers are enabled on new profiles. Disable them before connecting if the clipboard holds sensitive content. |
| Folders | Open selected Mac folders from Windows Explorer. Share only the folders the remote task needs. |
| Audio | Play remote audio on the Mac. Microphone and camera access are off by default. |
| USB | Availability depends on macOS driver ownership and host policy. Devices with identical vendor and product IDs may be forwarded together. |

<a id="motion"></a>
## 03　Tune motion and response

New profiles use automatic codec selection, Adaptive Retina and TCP. Frame interpolation is off by default.

| If you notice… | Try | Expected effect |
|---|---|---|
| Soft edges on colored text | H.264 4:4:4 | Preserves more color detail when the host supports it. |
| A large desktop is hard to drive | HEVC / H.265 | Offers high-resolution decoding on compatible hosts. |
| Uneven scrolling or window movement | Automatic frame interpolation | Inserts intermediate frames at the cost of some display latency. |
| Typing feels delayed | Turn interpolation off | Prioritizes original frames. Network round-trip time still applies. |
| A variable connection | Adaptive Retina over TCP | Lowers resolution during sustained link degradation and restores it on recovery. UDP is optional. |

### From the host to the display

1. **Negotiate.** FreeRDP and Windows negotiate a graphics format. The selected preference and active codec can differ.
2. **Decode.** VideoToolbox handles supported H.264 and HEVC streams in hardware. Metal converts color and composites the desktop.
3. **Detect motion.** A rigid shift can reuse original pixels. More complex movement can use VideoToolbox interpolation.
4. **Present.** Naru schedules frames against the display refresh cycle and skips generated frames that miss their slot.

Interpolation currently targets **single-monitor SDR sessions**. It needs real frames on either side of the movement. It cannot predict what you typed while the network was stalled.

<a id="keys"></a>
## 04　Session shortcuts

Hold **Control + Option + Command** and press a key.

| Shortcut | Action | Shortcut | Action |
|---|---|---|---|
| `⌃⌥⌘ F` | Toggle full screen | `⌃⌥⌘ Esc` | Release keyboard capture |
| `⌃⌥⌘ D` | Toggle display layout | `⌃⌥⌘ M` | Minimize |
| `⌃⌥⌘ I` | Session information | `⌃⌥⌘ L` | Open library |
| `⌃⌥⌘ R` | Reconnect | `⌃⌥⌘ W` | Disconnect |

<a id="lab"></a>
## 05　Read the session stats

<details>
<summary><strong>⌃⌥⌘ I　View a live diagnostics capture</strong></summary>

![Naru HUD reporting hardware AVC444v2 decoding over TCP](docs/images/hud.png)

The demo server sent the wave scene at 8 fps. Look for <code>Graphics</code> and <code>HW decode</code> to check the negotiated codec and decoder.

</details>

Remote updates tell you how often the PC sends changes. Presented frames tell you how frequently the Mac updates the display. Interpolation can raise the second number. If typing feels slow, check round-trip time and decode time too.

| Test | Result | Scope |
|---|---:|---|
| Windows 11 · 1080p · AVC444v2 · UDP | **84.4 fps** average | Decoded frames over eight seconds of scrolling in a console region |
| 30 fps source → 120 Hz · Auto | **117.2 fps** | Actual display presentations with a local RDP moving pattern |
| 30 fps source → 60 Hz · 2× | **59.2 fps** | Same pattern, about 17 ms additional median display latency |

<sub>Separate development runs on an Apple M1 Max. In the 120 Hz Auto run, median latency from client upload to presentation rose from 25.0 to 75.1 ms. This interval excludes the time from user input to frame arrival.</sub>

### Compatibility notes

- Windows 11 runs covered NLA and TLS, dynamic resolution, two and three displays, writing to a redirected folder and H.264. HEVC was verified on a host configured to offer it.
- AV1 is experimental with compatible FreeRDP servers. Do not assume it will be negotiated with a Windows host.
- The HDR path was tested with synthetic streams. SDR sessions preserve the original SDR presentation.

---

<p align="center"><sub>Captured with a test harness running Naru’s session window and renderer. The remote code and waveform are demo content. The library screenshots use sample profiles.</sub></p>
