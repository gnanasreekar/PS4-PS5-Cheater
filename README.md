# PS4/PS5 Cheater

A native macOS (Apple Silicon & Intel) SwiftUI application for scanning, inspecting, and modifying live game memory on jailbroken PlayStation 4 and PlayStation 5 consoles running `ps4debug` or `ps5debug` / `ps5debug-NG`.

## Functionality

### Console Connection & Payload Tools
- **Auto-Discovery**: Locate your PS4 or PS5 on the local network using UDP broadcast discovery (port `1010`).
- **TCP Debugger Client**: Connects over port `744` with automatic local-network retry, retrieves debug/firmware info, lists active processes, inspects process metadata (`TitleID`, executable path), and loads virtual memory maps (`vm_map`).
- **BinLoader Payload Sender**: Send `.bin` payloads directly from macOS to BinLoader ports (`9020`, `9021`, `9090`, or custom).
- **Console Notifications**: Trigger on-screen PlayStation toast notifications (`CMD_CONSOLE_NOTIFY`) directly from the app.

### High-Speed Memory Scanner
- **Multi-Worker TurboScan (`Auto (Turbo)`)**: Automatically detects `ps5debug-NG` TurboScan capabilities, completes the `CMD_PROC_AUTH` handshake, and distributes selected memory segments across up to 4 parallel server-resident AVX2 + physical-page aliasing workers for multi-gigabyte scans in seconds, plus instant server-side **Next Scan** filtering.
- **3-Worker Parallel Network Scanner (`Network (3x)`)**: Automatically used as a fallback on standard `ps4debug` / legacy `ps5debug` payloads (or selectable manually), merging contiguous memory sections and streaming matches live into the Results table with zero-allocation pointer scanning.
- **Legacy Console Scan (`Console (Legacy)`)**: Optional single-pass `CMD_PROC_SCAN` mode.
- **Supported Value Types**:
  - `1 Byte` (`UInt8` / `Int8`)
  - `2 Bytes` (`UInt16` / `Int16`)
  - `4 Bytes` (`UInt32` / `Int32`)
  - `8 Bytes` (`UInt64` / `Int64`)
  - `Float` (32-bit) & `Double` (64-bit)
  - `Array of Bytes (Hex)` with `??` wildcard support
  - `String (ASCII)`
- **Supported Comparisons**:
  - *First Scan*: `Exact Value`, `Bigger Than`, `Smaller Than`, `Value Between`, `Unknown Initial Value`
  - *Next Scan*: `Exact Value`, `Increased Value`, `Increased Value By`, `Decreased Value`, `Decreased Value By`, `Changed Value`, `Unchanged Value`, `Bigger Than`, `Smaller Than`, `Value Between`
- **Memory Section Management**:
  - Selects all `RW` sections by default on process attach.
  - Filter sections by name, address, or protection (`All`, `RW`, `R`, `RX`, `Selected`).
  - `Select All`, `Unselect All`, `Named RW` quick-select, optional `Filter` toggle (skip system libraries, non-RW, and `>= 256 MB` regions on `Select All`), `Shift+Click` range selection, and live `Selected / Total` + memory size counters.
- **Scan Telemetry**: Linear progress bar with percentage, live elapsed timer, live result streaming, and instant **Cancel**.

### Cheat List & Freeze Engine
- **Manage Cheats**: Add entries from Scan Results, Pointer Finder chains, or manual addresses.
- **Lock / Freeze Values**: Freeze selected cheats on a configurable timer interval (default `250 ms`), resolving pointer chains dynamically before writing.
- **Inline & Batch Editing**: Edit descriptions, types, hex toggles, groups, and values inline or batch-update multiple selected rows at once.
- **`.cht` Import & Export**: Save and load cheat tables in `.cht` format (`Cmd+S` / `Cmd+O`).

### Hex Editor
- **Live Memory Inspector**: Read `256 B` to `4 KB` blocks at any hex address with `Prev`/`Next` page navigation.
- **Inline Hex & ASCII Editing**: Modify individual bytes with orange change highlighting and commit edits directly to console memory.
- **In-Buffer Search**: Find hex byte patterns (with `??` wildcards) or ASCII strings inside the active view.

### Pointer Finder
- **Multi-Level Pointer Scanner**: Scan readable/writable memory for 64-bit pointer chains (`Depth 1–3`) within a configurable hex offset from a target address.
- **One-Click Integration**: Send discovered pointer chains straight to the **Cheat List** or inspect base addresses in the **Hex Editor**.

## Requirements

- macOS 13.0 or later
- Swift 6.0+ (included with Xcode / Command Line Tools)
- A jailbroken PS4 or PS5 running `ps4debug` / `ps5debug` / `ps5debug-NG` on your local network

## Building

```bash
swift build -c release
```

To package as a standalone macOS `.app` bundle:

```bash
APP="PS4-PS5 Cheater.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/PS4Cheater "$APP/Contents/MacOS/PS4Cheater"
chmod +x "$APP/Contents/MacOS/PS4Cheater"
codesign --force --deep --sign - "$APP"
```
