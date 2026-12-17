# Qwen4-35B-A3B trial

Runs Qwen4-35B-A3B on
[vllm-redshift](https://github.com/abhinand5/vllm-redshift) in place of the
production 27B. Only one model fits on the R9700, so production is offline
while the trial runs.

Status: draft, not yet run on `scar.lab`.

## Steps

```sh
scripts/redshift-trial.sh prepare   # production keeps serving
scripts/redshift-trial.sh start     # production goes offline here
scripts/benchmark.sh qwen4-35b-a3b-redshift --concurrency 4 --prompt-tokens 4096
scripts/redshift-trial.sh rollback  # production comes back
```

`prepare` downloads about 49 GB of weights plus the container image. The
weights go in `/var/lib/radiance-vllm/qwen4-trial`.

The trial uses the production port and also answers to `scar-coder`, so
existing clients reach it unchanged. Expect them to hit the trial model until
you roll back.

## Rollback

`start` rolls back by itself if the container fails, does not become healthy,
or gets the known-answer check wrong. Tool-calling failures are reported but
leave the trial running.

Rollback starts the original `radiance-vllm` container, which is stopped but
never recreated. The trial does not change the recorded known-good profile.

If the host reboots during a trial, neither model starts by itself. Run
`scripts/redshift-trial.sh rollback`.

## Differences from production

| | Production 27B | Trial |
|---|---|---|
| Context | 131,072 | 131,072 |
| Concurrent requests | 32 | 4; further requests queue |
| KV cache | FP8 | NVFP4 |
| Speculative decoding | Off | DFlash2, 7 tokens |

`benchmark.sh` reports the vLLM and ROCm versions as `unknown` for the trial,
because it looks them up in the production container.

## Removing it

After a rollback, delete `/var/lib/radiance-vllm/qwen4-trial` (some cache files
are owned by root) and remove the image with `docker image rm`.
