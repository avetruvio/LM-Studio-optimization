# LM-Studio-optimization

Automated PowerShell calibration and benchmarking script (`optimize-lmstudio.ps1`) for LM Studio on single- or mixed-GPU Windows workstations (such as an RTX 5070 12 GB + RTX 2080 8 GB).

## Features

- **Pre-flight checks**: Verifies `lms` is on `PATH` and the LM Studio local server (`http://127.0.0.1:1234/api/v0/models`) is reachable before starting.
- **Resume or reset cached results**: On startup, checks your Desktop for existing `lm-studio-optimized.csv` / `.json` files and prompts `(Y/N)`:
  - `Y`: Keeps all previous `PASS` results, skips them, and tests only failed or newly added models.
  - `N`: Deletes the previous result files (`Remove-Item -Force`) and runs a fresh calibration.
- **VRAM-aware GPU filtering**: Queries `nvidia-smi` for live free VRAM across all GPUs and skips `--gpu` offload ratios that exceed available memory.
- **Fast GPU-first calibration**: Probes `ctx=4096` first per GPU tier (`1.0 → 0.9 → 0.8 → 0.7 → 0.55 → 0.4 → 0.25 → 0.0`). If `4096` fails, it skips straight to the next lower GPU tier; if it passes, it steps context up (`8192 → 16384 → 32768`) to find the highest stable `(GPU, Context)` pair.
- **Warmup + benchmark**: Runs a 4-token warmup before timing a 32-token generation (`TokPerS` and `LatencyS`).
- **Multi-GPU placement guidance**: Tags each model as `5070 only` (≤ 10 GB), `60/40 split`, or `Split + RAM spill` based on estimated size and detected free VRAM.
- **Incremental export**: Writes `lm-studio-optimized.csv` and `lm-studio-optimized.json` to your Desktop after every model, and reloads `qwen/qwen3.6-35b-a3b` with its winning settings when done.

## Requirements

- Windows with PowerShell
- [LM Studio](https://lmstudio.ai/) with Local Server enabled on `127.0.0.1:1234` and `lms` CLI installed (**Developer → Install CLI**)
- NVIDIA driver + `nvidia-smi` (optional; falls back to 20 GB estimate if absent)

## Usage

```powershell
git clone https://github.com/avetruvio/LM-Studio-optimization.git
cd LM-Studio-optimization
powershell -ExecutionPolicy Bypass -File .\optimize-lmstudio.ps1
```

## Output

Results are saved to your Desktop as:
- `%USERPROFILE%\Desktop\lm-studio-optimized.csv`
- `%USERPROFILE%\Desktop\lm-studio-optimized.json`

Use the winning `GPU` and `Context` values as your reference in LM Studio (**My Models → Load Settings**) to lock in per-model defaults.
