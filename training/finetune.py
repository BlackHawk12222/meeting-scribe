#!/usr/bin/env python3
"""Fine-tune Parakeet TDT for Scribe with NVIDIA NeMo (see training/README.md).

Runs on a Linux machine with an NVIDIA GPU (a rented cloud GPU is enough). It starts from the
same model Scribe ships (Parakeet TDT 0.6B v2, CC-BY-4.0) and keeps its vocabulary, so the
result converts to Core ML exactly like v2 and loads in Scribe with AsrModels.loadLocal.

    python finetune.py --train data/train_manifest.json --val data/val_manifest.json \
        --out runs/scribe-v1 --max-steps 20000

A fine-tune changes a model that already works: keep the learning rate low and watch the
validation WER. If it rises while training loss falls, stop: the model is forgetting.
"""

import argparse
import os

import lightning.pytorch as pl
import nemo.collections.asr as nemo_asr
from lightning.pytorch.callbacks import ModelCheckpoint
from omegaconf import OmegaConf


def data_config(manifest, batch, shuffle, max_seconds):
    return OmegaConf.create({
        "manifest_filepath": manifest,
        "sample_rate": 16000,
        "batch_size": batch,
        "shuffle": shuffle,
        "num_workers": 8,
        "pin_memory": True,
        "max_duration": max_seconds,
        "min_duration": 0.3,
        "use_start_end_token": False,
    })


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="nvidia/parakeet-tdt-0.6b-v2", help="starting model (Hugging Face name or .nemo file)")
    ap.add_argument("--train", required=True)
    ap.add_argument("--val", required=True)
    ap.add_argument("--out", default="runs/scribe")
    ap.add_argument("--batch", type=int, default=16)
    ap.add_argument("--lr", type=float, default=1e-5, help="low on purpose: this is a fine-tune")
    ap.add_argument("--warmup", type=int, default=500)
    ap.add_argument("--max-steps", type=int, default=20000)
    ap.add_argument("--val-every", type=int, default=1000, help="validate every N steps")
    ap.add_argument("--max-seconds", type=float, default=20.0)
    ap.add_argument("--freeze-encoder", action="store_true",
                    help="train only the decoder and joint (safer with little data)")
    ap.add_argument("--gpus", type=int, default=1)
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    if args.base.endswith(".nemo"):
        model = nemo_asr.models.ASRModel.restore_from(args.base)
    else:
        model = nemo_asr.models.ASRModel.from_pretrained(args.base)

    model.setup_training_data(train_data_config=data_config(args.train, args.batch, True, args.max_seconds))
    model.setup_validation_data(val_data_config=data_config(args.val, args.batch, False, args.max_seconds))
    model.setup_optimization(optim_config=OmegaConf.create({
        "name": "adamw",
        "lr": args.lr,
        "betas": [0.9, 0.98],
        "weight_decay": 1e-3,
        "sched": {"name": "CosineAnnealing", "warmup_steps": args.warmup, "min_lr": args.lr / 10,
                  "max_steps": args.max_steps},
    }))
    if args.freeze_encoder:
        model.encoder.freeze()

    checkpoint = ModelCheckpoint(dirpath=args.out, monitor="val_wer", mode="min", save_top_k=3,
                                 filename="scribe-{step}-{val_wer:.4f}")
    trainer = pl.Trainer(
        accelerator="gpu",
        devices=args.gpus,
        strategy="ddp" if args.gpus > 1 else "auto",
        precision="bf16-mixed",
        max_steps=args.max_steps,
        val_check_interval=args.val_every,
        check_val_every_n_epoch=None,
        log_every_n_steps=50,
        gradient_clip_val=1.0,
        callbacks=[checkpoint],
        default_root_dir=args.out,
    )
    model.set_trainer(trainer)
    trainer.validate(model)   # the starting point's validation WER, to compare against
    trainer.fit(model)

    best = checkpoint.best_model_path
    if best:
        model = type(model).load_from_checkpoint(best)
    path = os.path.join(args.out, "scribe-parakeet.nemo")
    model.save_to(path)
    print(f"saved {path} (best checkpoint: {best or 'last step'})")


if __name__ == "__main__":
    main()
