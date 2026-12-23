<p align="center"><img src="docs/icono.png" width="128" alt=""></p>
<h1 align="center">MacDiag</h1>
<p align="center">Live status and hardware tests for Apple Silicon Macs.<br>
<a href="README.md">Castellano</a></p>

## Downloads
| File | What it is |
|---|---|
| 💿 **[MacDiag.dmg](../../releases/latest/download/MacDiag.dmg)** | The app, ready to install |
| 📦 [Source code (zip)](../../archive/refs/heads/main.zip) | All the app's code |
| 📦 [Source code (tar.gz)](../../archive/refs/heads/main.tar.gz) | All the app's code |

> The app's interface is in Spanish only.

![Status](docs/estado.png)

## What it does
- **Estado** (status): live CPU, GPU, Neural Engine, memory, power, battery, SSD and network. Also the apps using the
  most memory and, with the menu bar item on, which ones keep growing.
- **Pruebas** (tests): stability, CPU and GPU stress, memory, Neural Engine and SSD. They check results and count errors.
- **Resultados** (results): history by test type, with charts.
- **Menu bar**: the key figures always in view, with a live panel.

## Menu bar and panel
The menu bar shows memory, CPU, GPU and battery. Click it to open the panel with the rest of the readings.

<p align="center"><img src="docs/panel.png" width="480" alt="Menu bar with the panel open"></p>

## Real time, low overhead
- **One reading per second** for CPU, GPU, memory, SSD and network, and every two seconds for the battery.
- **Only when needed**: the window stops reading when it isn't visible, and the menu bar when the display is asleep,
  except for memory per app, measured every 10 minutes.
- **A single redraw per second**: the menu bar and the panel share the same readings, and the bar isn't redrawn if nothing changes.
- **Light**: measured on an M4 MacBook Air, the menu bar uses around 1 % of one core (4 % with the panel open) and about 70 MB
  of memory.

## Tests
![Tests](docs/pruebas.png)

## Results
Every test is saved with its verdict, temperature and power over time, and the averages for each step.
This is a real example: an 11 and a half minute stress test on an M4 MacBook Air.

![Results](docs/resultados.png)

## Report
It brings together all saved tests, the battery, the SSD and the system log, and rates each item. Click one to see the data
behind it. It is also saved as Markdown and JSON. It takes about 35 seconds and puts no load on the Mac.

![Report](docs/informe.png)

## Before testing
- Tests heat up the Mac. They need the charger and at least 50 % battery, and **stop on their own** if it gets too hot,
  if temperature readings are lost or if you unplug the charger.
- The SSD test writes 1 GB, reads it back and deletes it.
- The stress test asks for the administrator password to read power with `powermetrics`.
- This is a hobby tool: it does not replace Apple's diagnostics.

## Compatibility
**macOS 14 or later** on **Apple Silicon**. Only tested on an M4 MacBook Air with macOS 15. Other chips may miss some
readings; per-core temperatures, and their 115 °C limit, exist only on the M4. Some readings use private macOS
interfaces (IOReport, SMC) that Apple may change.

## Install
1. Download [MacDiag.dmg](../../releases/latest/download/MacDiag.dmg) and drag MacDiag to Applications.
2. The app is not notarized by Apple, so macOS blocks it the first time. Open it, dismiss the warning and click
   **Open Anyway** in System Settings → Privacy & Security.
3. Optional, for SSD health: `brew install smartmontools`.

## Data
Everything stays on your Mac, in `~/Library/Application Support/MacDiag`. The app sends nothing.

## Build
```sh
./compilar.sh --sin-instalar   # leaves the app in .build/MacDiag.app
./compilar.sh                  # also installs it in /Applications
```

## License
[PolyForm Noncommercial 1.0.0](LICENSE): you may use, study, modify and share it for **noncommercial** purposes.
Any commercial use requires prior permission: ask by opening an [issue](../../issues).
