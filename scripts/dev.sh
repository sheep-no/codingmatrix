#!/bin/bash
# 开发服务器启动脚本

set -e

echo "======================================"
echo "启动开发服务器"
echo "======================================"

# 检查环境变量
if [ ! -f .env ]; then
    echo "警告：.env 文件不存在，从 .env.example 复制"
    cp .env.example .env
    echo "请编辑 .env 文件配置环境变量"
fi

# 创建日志目录
mkdir -p logs

# 启动应用：仅监听回环，对外统一由 Nginx / Vite 代理暴露，避免绕过入口直连后端
echo "启动 FastAPI 应用..."
python -m uvicorn app.main:app --reload --host 127.0.0.1 --port 8000
