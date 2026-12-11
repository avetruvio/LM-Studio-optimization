# LM-Studio-optimization

Automated PowerShell calibration and benchmarking script (`optimize-lmstudio.ps1`) for LM Studio on single- or mixed-GPU Windows workstations (such as RTX 5070 + RTX 2080).

## What it does
- **Pre-flight checks**: Verifies `lms` CLI and `http://127.0.0.1:1234/api/v0/models` are live.
- **VRAM-aware GPU filtering**: Queries `nvidia-smi` for live free VRAM and skips impossible `--gpu` offload ratios.
- **GPU-first calibration**: Probes `ctx=4096` first per GPU tier (`1.0 → 0.0`), then steps context up (`8192 → 16384 → 32768`) on the highest passing GPU tier.
- **Warmup + benchmark**: Runs a 4-token warmup before timing a 32-token generation (`tok/s` and latency).
- **Incremental export**: Writes `lm-studio-optimized.csv` and `lm-studio-optimized.json` to your Desktop after every model, and leaves the primary model loaded at the end.

## Usage

```powershell
powershell -ExecutionPolicy Bypass -File .\optimize-lmstudio.ps1
```
