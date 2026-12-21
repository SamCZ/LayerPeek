# Layerpeek

A peek at your resin printers from your iPhone or your Mac: what each one is doing, how far the print is,
and its live camera, with a notification (and a picture from the camera) whenever something changes.

<p align="center">
  <img src="Screenshots/iphone-overview.jpg" width="30%" alt="The overview on an iPhone: two printers, each with its live camera, the file it prints and how far it is">
  <img src="Screenshots/iphone-detail.jpg" width="30%" alt="One printer's screen: camera, state, Pause and Stop, file, progress, layer and times">
  <img src="Screenshots/iphone-notification.jpg" width="30%" alt="A notification: print finished, with the file name and how long it took">
</p>
<p align="center">
  <img src="Screenshots/mac-detail.png" width="92%" alt="The same printer's screen in the Mac app">
</p>

Layerpeek talks to the printers directly, over your own network. There is no account and no cloud, and the
app connects to nothing but the addresses you give it.

Nearly all it does is look. The one thing it can do to a printer is pause, resume or stop a running print,
and only when you press the button and say yes to the question that follows. It never starts a print, never
deletes or uploads a file, and never logs in to a printer.

> Layerpeek is an independent hobby project. It is not affiliated with or endorsed by ELEGOO, UniFormation
> or CBD-Tech (ChiTu); their names are here only to say which printers it talks to. It comes without any
> warranty (see [LICENSE](LICENSE)): a printer is a machine, so keep an eye on yours.

## Printers

| Printer | Type in the app | State | Camera | Pause, resume, stop |
| --- | --- | --- | --- | --- |
| ELEGOO Jupiter 2 | ELEGOO HTTP | `GET /info`, `GET /status` on port 8080, every 3 s | `rtsp://<address>:8554/camera` (LIVE555) | no ([why](#pausing-and-stopping-a-print)) |
| UniFormation GK3 Pro | SDCP V3 | WebSocket `ws://<address>:3030/websocket`, the printer reports changes | `rtsp://<address>:554/video` | yes |

These two are the printers it was built for and tried with (Jupiter 2 on firmware 01.00.02.25, GK3 Pro on
V1.4.5). Other printers that speak SDCP V3.0.0, which is what CBD / ChiTu mainboards do
(UniFormation GK3, ELEGOO Saturn 4 Ultra and others), should show their state as type *SDCP V3*; their
cameras may have habits of their own. None of those has been tried. If you try one, an issue saying what
worked and what did not is welcome.

## Building it

There is no App Store version: you build it yourself with Xcode (16 or newer). It runs on iOS 17 and macOS 14
or newer, and uses nothing but Apple's own frameworks.

Printers are added by their address under **+**: a name, the type from the table above, and the address the
printer shows in its network settings. The app asks for Local Network access on first launch; without it
nothing can be reached.

### In the iOS Simulator

Open `Layerpeek.xcodeproj`, choose a simulator, and run. Nothing to set up.

In the Simulator the app is a process on the Mac, so the Mac's firewall applies. The GK3 Pro's camera sends
its video as UDP packets *to* the app; if the firewall is on, macOS asks whether Layerpeek may accept
incoming connections. Allow it, or that picture never arrives (the app says so). A real iPhone has no such
firewall. The Jupiter 2 falls back to video inside its TCP connection and works either way.

### On an iPhone

Signing needs two things of yours, and they live in a file that is not in git:

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Put your team's id and an identifier of your own into `Config/Local.xcconfig`. Then run from Xcode with the
phone connected and unlocked, or:

```bash
xcodebuild -project Layerpeek.xcodeproj -scheme Layerpeek -configuration Release -destination "platform=iOS,name=<phone name>" -derivedDataPath build -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
```

```bash
xcrun devicectl device install app --device "<phone name>" build/Build/Products/Release-iphoneos/Layerpeek.app
```

The app runs for as long as the provisioning profile it was signed with: a year with a team of the paid
Apple Developer Program, seven days with a free Personal Team. After that it no longer opens until it is
installed again, which keeps its settings.

### On a Mac

The same app runs as a Mac app, built with Mac Catalyst. With `Config/Local.xcconfig` filled in as above,
build it, quit a copy that is running, and move it into Applications:

```bash
xcodebuild -project Layerpeek.xcodeproj -scheme Layerpeek -configuration Release -destination "platform=macOS,variant=Mac Catalyst" -derivedDataPath build build
```

```bash
rm -rf /Applications/Layerpeek.app && mv build/Build/Products/Release-maccatalyst/Layerpeek.app /Applications/
```

Start it from there, not from the build folder: the Mac takes notifications only from an app it can find by
its identifier (yours, with `.mac` added), and that it cannot for a copy in a build or temporary folder
("Notifications are not allowed for this application"). Moved rather than copied, so that there is one of
it. It is signed with your team's Apple Development certificate and needs nothing registered in the
developer account, no profile either.

On its first start macOS asks about notifications, about devices on the local network and, with the
firewall on, about incoming connections. All three want a yes; the last is for the cameras, whose video
arrives as UDP packets. See [On a Mac](#on-a-mac-1) under Notifications for what it does while its window
is away.

## Notifications

The app tells you, with a notification, whenever a printer starts doing something else: a print begins,
pauses, goes on, finishes, is stopped, fails, or the printer goes back to idle. A picture from the printer's
camera, taken at that moment, is attached (pull the notification down, or press it, to see it large). A tap
opens that printer. The steps within a print (lowering, exposing, lifting) are not told, and neither is a
printer that merely cannot be reached.

### On an iPhone

iOS does not let an app watch in the background, so there are three ways a change reaches you:

- **While the app is open** it sees every change within seconds.
- **While it is not**, iOS wakes it now and then ("Background App Refresh") for a look at the printers. When
  that happens is up to iOS: it can be minutes or hours after the change, and it does not happen at all when
  Background App Refresh is off, in Low Power Mode, or after the app was swiped away in the app switcher.
  Whatever changed in the meantime is told at that look, or at the latest when the app is next opened.
- For a print that is running when the app leaves the screen, a notification is left for the moment the
  printer expects to be done ("Should be finished about now", without a picture). It arrives on time whatever
  iOS does, and is replaced by the real one, with its picture, as soon as the app gets to look.

### On a Mac

None of that waiting is needed. A Mac does not put the app to rest, so it follows the printers for as long
as it is running and tells every change within seconds, also with its window minimized, hidden or closed.
Closing the window does not quit the app: it stays in the Dock, and a click there, or on one of its
notifications, brings the window back. There are no "should be finished" notifications on a Mac.

- The app has to be running, on a Mac that is awake. Nothing is told while the Mac sleeps or after the app
  was quit; what changed meanwhile is told when it next looks (after waking, at its next start). To have it
  running always, add it under System Settings > General > Login Items.
- A Focus (Do Not Disturb, Sleep, ...) keeps the banners back like any other app's: they are in Notification
  Centre, silently, unless Layerpeek is among the apps that Focus allows.
- The cameras run only while a window of the app is on screen and the screen is on, so only then does the
  app count as one of the GK3 Pro's two viewers. With the window away a notification still gets its picture:
  the camera is opened for that moment. Camera sessions are also ended before the Mac sleeps and when the app
  is quit (after a crash or a kill, the next start ends what was left, as on the iPhone).

## Pausing and stopping a print

A printer's own screen (tap it in the overview) has, right under its state, the buttons that fit what the
print is doing: **Pause** and **Stop** while it prints, **Resume** and **Stop** while it is paused, **Stop**
alone while it is pausing or in trouble, none once it is over. A press only brings up a question, which for
Stop names the file and the layer it would end at; the request goes to the printer when you say yes there,
once, and is never repeated on its own. What comes of it is what the printer then reports. If it refuses, or
does not answer within 10 seconds while its state stays as it was, the app says so.

Only printers of type SDCP V3 have the buttons. The requests are the ones the
[published SDCP V3.0.0 description](https://github.com/cbd-tech/SDCP-Smart-Device-Control-Protocol-V3.0.0)
gives (`Cmd` 129 pause, 131 continue, 130 stop, each with empty `Data`, answered with `Ack` 0).
**They have been tried against the stand-in below, not yet against a print on a real printer**: the first
time, try Pause and then Resume early in a print that does not matter.

The ELEGOO Jupiter 2 has no buttons. It takes such requests only inside a session, which it gives to one
address at a time (`/login`), and that is usually the PC the slicer runs on; the app says so on the
printer's screen.

## Trying it without a printer

Two small Python scripts (no packages needed) play a printer on your Mac, so that notifications and the
buttons can be tried without a print at stake. Start one, add a printer at `127.0.0.1` in the Simulator or
in the Mac app, and tell it what to "do". Give the printer in the app a real camera's address if you want
pictures.

`Tools/fakeprinter.py` plays an ELEGOO printer (type *ELEGOO HTTP*):

```bash
python3 Tools/fakeprinter.py
```

```bash
curl -s "127.0.0.1:8080/_set/printing?left=5400&file=hull.goo"
```

```bash
curl -s 127.0.0.1:8080/_set/finished
```

(also `idle`, `paused`, `stopped`, `error`, `receiving`).

`Tools/fakesdcp.py` plays an SDCP printer (type *SDCP V3*), including what it does when asked to pause or
stop:

```bash
python3 Tools/fakesdcp.py
```

```bash
curl -s "127.0.0.1:3030/_set/printing?left=5400&file=hull.ctb"
```

```bash
curl -s 127.0.0.1:3030/_answer/refuse
```

(also `silent`: neither does what it is asked nor answers; `mute`: does it without answering; `agree`), and

```bash
curl -s 127.0.0.1:3030/_log
```

lists every request for the print it got.

## The parts

- `PrinterKit/` is a Swift package without any UI: the two printer protocols, an RTSP/RTP client, H.264
  depacketizing and decoding (VideoToolbox), and noticing status changes. It also builds on macOS, which is
  how it is tested, and it comes with a small command-line tool for looking at a printer from the Mac:

  ```bash
  cd PrinterKit && swift test
  ```

  ```bash
  cd PrinterKit && swift run printerprobe status sdcp 192.168.1.50
  ```

  ```bash
  cd PrinterKit && swift run printerprobe camera elegoo 192.168.1.51 --seconds 10 --png frame.png --trace
  ```

- `Layerpeek/` is the SwiftUI app: the overview with every printer's camera, a screen per printer (with the
  buttons for its print), the camera on the whole screen (pinch to zoom, share a picture), and the printer
  editor. What only the Mac version does is behind `#if targetEnvironment(macCatalyst)`: in `AppModel.swift`
  ("On a Mac") and `MacEvents.swift` (sleep, wake, quitting, the window for a clicked notification).
- `Config/` holds the signing settings (`Signing.xcconfig`, and your own `Local.xcconfig` next to it).
- `Tools/` holds the two stand-in printers.

## Things the cameras need (and a stock player does not do)

Both cameras speak RTSP with H.264, and both have habits that make ordinary players give up on them. If you
are writing your own client for one of these printers, this is the part to read.

**UniFormation GK3 Pro**

- Its RTSP server never lets go of a session unless it is sent `TEARDOWN`: not when the connection closes,
  not after its own advertised timeout. Each session left behind keeps streaming (about 4 Mbit/s) and counts
  as a viewer. Once the printer counts 2 viewers it refuses to hand out the camera address over SDCP
  (`Cmd 386` answers `Ack: 1`) until it is restarted. This is why the camera tends to work once and then
  never again. So the app always tears down (also when it goes to the background), writes the id of every
  open session to a journal, and tears down what an earlier run left behind before it sets up a new one.
  The RTSP server itself does not enforce the limit, so the app falls back to the known address when the
  printer refuses.
- It only understands the transport spelled `RTP/AVP/UDP`. For plain `RTP/AVP` it answers 200 with a garbage
  port and sends the video nowhere. UDP only.
- The video is the encoder's byte stream (start codes included) cut into FU-A packets of NAL type 0, without
  marker bits, on a 9000 Hz clock, with SPS/PPS only inside the stream.

**ELEGOO Jupiter 2**

- `/login` binds the printer to one client address. The app never calls it: doing so would lock out the PC
  the slicer runs on. State and camera need no login; pausing and stopping would, which is why the app does
  not offer them for this printer.
- The printer's service restarts on requests it does not expect; the app sends only the two `GET`s above.
- LIVE555 drops a stream carried inside the RTSP connection for good when a write blocks for half a second,
  which Wi-Fi pauses do cause. Hence UDP first, TCP as the fallback.

## Debug launch arguments

In the commands below, `<identifier>` is the app's identifier: `com.example.Layerpeek` unless you set your
own in `Config/Local.xcconfig`.

Debug builds open a screen straight away with `-Layerpeek.debugScreen detail|fullscreen|editor|add`
(and `-Layerpeek.debugPrinter 1` for the second printer), which is handy for screenshots:

```bash
xcrun simctl launch booted <identifier> -Layerpeek.debugScreen detail -Layerpeek.debugPrinter 1
```

The Simulator has no Background App Refresh. To try the look from the background there, launch with
`-Layerpeek.debugBackgroundCheck 8`: it then happens 8 seconds after the app left the screen.

On a Mac, debug builds can rehearse what cannot be done at will. The argument below makes the app behave as
if the screen went dark 10 seconds after its start and came back on at 20, the Mac went to sleep at 30 and
woke at 40, and a notification about the first printer was clicked at 50 (it is not really asleep, so what
the app then does to the cameras can be watched):

```bash
open -n /Applications/Layerpeek.app --stderr /tmp/layerpeek.log --args -Layerpeek.debugMacEvents "10:NSWorkspaceScreensDidSleepNotification 20:NSWorkspaceScreensDidWakeNotification 30:NSWorkspaceWillSleepNotification 40:NSWorkspaceDidWakeNotification 50:click"
```

Debug builds also say on stderr what they do about notifications and the looks from the background: a line
for every notification (with the size of its picture), every request to iOS for a look, and every look. For
a phone, start the app from the Mac to see them (`--` keeps the app's own arguments apart):

```bash
xcrun devicectl device process launch --device <phone name> --console -- <identifier> -Layerpeek.debugBackgroundCheck 8
```

## Licence

[MIT](LICENSE).
