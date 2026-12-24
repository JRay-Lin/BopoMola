"""和別人共用一台機器：別人的模型在算就讓一下，GPU 記憶體快滿就等。同時只跑一個工作（lock）。"""
import fcntl
import re
import subprocess
import time

import mlx.core as mx

FULL = 92e9  # 全機 GPU 記憶體；這台的上限約 107 GB，太滿時別人的服務會被迫卸載模型
_lock = None


def alone(limit_gb):
    """整台只留一個自己的工作，並限制自己的快取。"""
    global _lock
    _lock = open("/tmp/ghost-llm.lock", "w")
    fcntl.flock(_lock, fcntl.LOCK_EX)
    mx.set_cache_limit(int(1e9))
    mx.set_memory_limit(int(limit_gb * 1e9))


def in_use():
    r = subprocess.run(["ioreg", "-r", "-d", "1", "-c", "IOAccelerator"], capture_output=True, text=True).stdout
    return max([int(x) for x in re.findall(r'"In use system memory"=(\d+)', r)] or [0])


def others_busy():
    me = subprocess.run(["whoami"], capture_output=True, text=True).stdout.strip()
    r = subprocess.run(["ps", "-Axo", "user,%cpu,command"], capture_output=True, text=True).stdout
    return any(l.split()[0] != me and float(l.split()[1]) > 25 for l in r.splitlines()[1:] if "llama-server" in l or "mlx" in l)


def give_way(need_gb=0, most=60):
    """回傳等了幾秒。別人在算最多等 most 秒；記憶體不夠就一直等。"""
    t = time.time()
    while (others_busy() and time.time() - t < most) or in_use() + need_gb * 1e9 > FULL:
        mx.clear_cache()
        time.sleep(5)
    return time.time() - t
