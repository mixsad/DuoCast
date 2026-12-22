#!/bin/bash
# DuoCast 发送端启动脚本（双击运行）
# 用法：先在 Windows 上双击 DuoCast.exe，再双击本文件。
# 如果 Windows 的 IP 变了，改下面这一行的 HOST。
HOST="192.168.3.41"
PORT="47777"

cd "$(dirname "$0")"
echo "=============================================="
echo " DuoCast 发送端 → $HOST:$PORT"
echo " 首次运行请给「终端」开启："
echo "   系统设置 → 隐私与安全性 → 屏幕录制 / 辅助功能"
echo " 按 Ctrl+C 停止"
echo "=============================================="
exec ./duocast-sender --host "$HOST" --port "$PORT" "$@"