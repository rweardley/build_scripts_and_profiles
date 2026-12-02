#!/bin/bash

#SBATCH -A ZEA-P007-ZENITH-GPU
#SBATCH -J Cardinal
#SBATCH -p mi355x
#SBATCH --nodes=1
#SBATCH --ntasks=32
#SBATCH --gres=gpu:2
#SBATCH --time=02:00:00
#SBATCH --mail-type=NONE

echo "Changed directory to $(pwd)."
echo
echo "JobID: $SLURM_JOB_ID"
echo "======"
echo "Time: $(date)"
echo "Running on node: $(hostname)"
echo "Current directory: $(pwd)"

bash build-cardinal.sh
