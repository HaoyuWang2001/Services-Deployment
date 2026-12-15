#!/usr/bin/env bash
#
# k8s-1-mooncake-build-image 的 stop 脚本。
#
# 构建脚本是 run-to-completion 任务：runtime 容器由 build-mooncake-runtime-image.sh
# 创建（名称为 <RUNTIME_CONTAINER>-<COMMIT_ID>），构建失败时会故意保留现场便于排查。
# 本脚本在「停止 / 删除实例」时兜底清理该容器：
#   - 实例被手动停止 / 删除：进程组被杀后构建脚本的收尾逻辑不会执行，容器会残留
#   - 构建失败的残留现场：确认不再需要排查后，停止实例即可清理
#
# 安全约束：
#   1. 只删除本实例变量快照推导出的那一个容器名，不按前缀批量删除；
#   2. 容器不存在视为已清理（幂等，返回 0）；
#   3. 变量为空或仍是 <你的工号> 占位值 → 不可能有对应容器（构建预检就会失败），
#      提示后按「无需清理」返回 0，避免停止流程报无意义的清理失败。
#
#   4. 构建失败留下的现场（run/keep-runtime-container 记录的容器）不删除，
#      只提示清理方式：产物只在容器内，删了容器就取不回来。
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RUNTIME_CONTAINER="${RUNTIME_CONTAINER:-}"
COMMIT_ID="${COMMIT_ID:-}"

INFO()  { echo "[INFO  $(date '+%F %T')] $*"; }
WARN()  { echo "[WARN  $(date '+%F %T')] $*" >&2; }
ERROR() { echo "[ERROR $(date '+%F %T')] $*" >&2; }

command -v docker >/dev/null 2>&1 || { ERROR "未找到 docker"; exit 1; }

for VAR_NAME in RUNTIME_CONTAINER COMMIT_ID; do
    if [[ -z "${!VAR_NAME}" ]]; then
        WARN "${VAR_NAME} 为空，无法确定 runtime 容器名，跳过清理"
        exit 0
    fi
    if [[ "${!VAR_NAME}" == *"<"* || "${!VAR_NAME}" == *">"* ]]; then
        WARN "${VAR_NAME} 仍是占位值（${!VAR_NAME}），跳过清理（请改为你的实际工号后再启动）"
        exit 0
    fi
done

CONTAINER_NAME="${RUNTIME_CONTAINER}-${COMMIT_ID}"
KEEP_MARKER="${SCRIPT_DIR}/run/keep-runtime-container"
INFO "清理 runtime 容器: ${CONTAINER_NAME}"

if ! docker inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
    INFO "容器不存在（已清理），无需操作"
    exit 0
fi

# 构建失败现场：产物只在容器内，保留容器并提示手动清理方式
if [[ -f "${KEEP_MARKER}" ]]; then
    KEEP_NAME="$(head -n1 "${KEEP_MARKER}" 2>/dev/null || true)"
    if [[ "${KEEP_NAME}" == "${CONTAINER_NAME}" ]]; then
        WARN "构建失败现场已保留，跳过删除: ${CONTAINER_NAME}"
        WARN "排查完成后清理: docker rm -f ${CONTAINER_NAME} && rm -f ${KEEP_MARKER}"
        exit 0
    fi
fi

docker rm -f "${CONTAINER_NAME}" >/dev/null
if docker inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
    ERROR "容器删除失败（仍存在）: ${CONTAINER_NAME}"
    ERROR "排查: docker inspect ${CONTAINER_NAME}"
    exit 1
fi

INFO "runtime 容器已删除: ${CONTAINER_NAME}"
