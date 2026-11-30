# Live updates

## Why

Logibat used to poll every two minutes. A mouse switched off, put on charge, or woken up could show stale data for up to two minutes, and every poll sent radio traffic to every paired device.

Logitech devices already push the events that matter over the same HID++ channel Logibat reads batteries from. Listening to them makes the menu bar react within about two seconds and cuts scans from 30 to about 6 per hour.

## How

`Sources/DeviceMonitor.swift` keeps the Logitech vendor interfaces (usage pages `0xFF00` and `0xFF43`) open. It never opens pointer or key input. It does not read batteries itself: whenever something may have changed, it asks the app to run the existing `scanBatteries()`.

It reacts to:

| Source | Report | Meaning |
|---|---|---|
| macOS | device matched or removed | Receiver plugged in or out, Bluetooth device connected or disconnected |
| Receiver | HID++ 1.0 `0x41` | Paired device switched on or off (bit `0x40` set means link lost) |
| Device | HID++ 2.0 event, software ID 0 | Battery change (`0x1004`), reconnect (likely `0x1D4B`), and others |

Replies to Logibat's own scans carry software IDs 8 to 14 and are ignored.

The receiver only sends `0x41` after its notification register (`0x00`) has the wireless flag (`0x000100`) set. The monitor reads the register, adds the flag while keeping existing ones, and confirms the write. The flag is cleared when the receiver loses power, so the monitor sets it whenever a receiver appears and again after the Mac wakes. It is left on at quit, as Logi Options+ does; it has no effect when no software is listening.

In `main.swift`:

- Events are coalesced for 2 seconds before one scan. A reconnect sends a burst, and its first battery value can be stale (it reported 70% and then 100% within 0.7 seconds in testing).
- A change that arrives during a scan queues another scan when it finishes.
- When every receiver has confirmed the flag, the periodic check runs every 10 minutes as a safety net. Otherwise it stays at 2 minutes, as before.
- Manual refresh and the check after wake are unchanged.

## Testing

Run the app with `--trace` to print monitor events and scan results:

```bash
Logibat.app/Contents/MacOS/Logibat --trace
```

Tested with an MX Master 4 on a Bolt receiver (`0xC548`): power off, power on, charging start and stop each updated within about 2.1 seconds. Not yet tested: Unifying receivers, Bluetooth-only devices, re-arming after wake, and whether a sleeping mouse sends the same link-lost report as one switched off.
