#!/usr/bin/env bash
# Identifica a imagem do Airflow pelo conteúdo de airflow/ (Dockerfile e
# requirements). O CI de deploy guarda a imagem pronta em
# s3://<bucket>/deploy/airflow-<hash>.tar.gz e o ciclo carrega a mesma: o
# CodeBuild não baixa nada do Docker Hub (limite de downloads anônimos).
# Uso: ciclo/hash-imagem.sh [raiz do projeto]
set -euo pipefail
cd "${1:-.}"
cat airflow/Dockerfile airflow/requirements.txt | sha256sum | cut -c1-16
