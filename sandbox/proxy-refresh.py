#!/usr/bin/env python3
"""刷新 data/proxy.env：用本会话的代理凭证写唯一临时文件（值经 shlex.quote），
curl 探测 https://ilinkai.weixin.qq.com/ 通过才原子替换；不通则保留旧文件。

本沙箱的出口直连腾讯会被拦截（SSL WRONG_VERSION_NUMBER），只有带认证的
出口代理能连通 ilink；ilink.py 本身不管理代理，靠 urllib 默认读环境变量，
所以凭证要靠本脚本维护。systemd 服务与提醒脚本都从 data/proxy.env
（EnvironmentFile / source）读取凭证；服务只在启动时读一次文件，换凭证
后要重启服务才生效。

退出码：0 = 文件当前可用（已替换，或新凭证不通但旧文件仍通）；
2 = 新旧凭证均不通；1 = 本会话无代理凭证且无旧文件可用，或内部错误。
只打印状态与 http 码，绝不打印凭证内容。
注意：带认证的出口代理一般会校验口令，过期口令返回 407（curl -w 显示
为 000），探测能区分新旧口令；但有的代理对未知用户名反而放行，不要用
假账号测探测。防写坏靠 shlex.quote，防过期靠探测与发送时用活凭证。

环境变量：
  ILINK_DATA_DIR  数据目录，默认 <仓库根>/data
  PROXY_ENV_FILE  目标文件，默认 $ILINK_DATA_DIR/proxy.env
"""
import os
import shlex
import subprocess
import sys
import tempfile

REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA_DIR = os.environ.get("ILINK_DATA_DIR") or os.path.join(REPO_DIR, "data")
TARGET = os.environ.get("PROXY_ENV_FILE") or os.path.join(DATA_DIR, "proxy.env")
KEYS = ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy",
        "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy",
        "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE"]
PROBE_URL = "https://ilinkai.weixin.qq.com/"


def session_vars():
    return {k: os.environ[k] for k in KEYS if k in os.environ}


def parse_env_file(path):
    """用 shlex 解析 KEY=quoted-value 行，还原准确的值。"""
    out = {}
    try:
        with open(path) as f:
            for raw in f:
                raw = raw.strip()
                if not raw or "=" not in raw:
                    continue
                try:
                    tokens = shlex.split(raw)
                except ValueError:
                    continue
                if len(tokens) != 1 or "=" not in tokens[0]:
                    continue
                k, v = tokens[0].split("=", 1)
                out[k] = v
    except FileNotFoundError:
        return None
    return out


def probe(vars_dict):
    """用给定凭证探测 PROBE_URL；返回 http 码，失败返回 '000'。"""
    if not vars_dict:
        return "000"
    env = dict(os.environ)
    env.update(vars_dict)
    try:
        r = subprocess.run(
            ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
             "--max-time", "15", PROBE_URL],
            env=env, capture_output=True, text=True, timeout=30)
        return (r.stdout or "").strip() or "000"
    except Exception:
        return "000"


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    new_vars = session_vars()
    if not new_vars:
        print("no_proxy_vars_in_session")
        old = parse_env_file(TARGET)
        code = probe(old) if old is not None else "000"
        print(f"old_probe={code}")
        return 0 if code not in ("407", "000") else 2
    fd, tmp = tempfile.mkstemp(dir=DATA_DIR, prefix="proxy.env.new.")
    try:
        with os.fdopen(fd, "w") as f:
            for k in KEYS:
                if k in new_vars:
                    f.write(f"{k}={shlex.quote(new_vars[k])}\n")
        os.chmod(tmp, 0o600)
        code = probe(new_vars)
        if code not in ("407", "000"):
            os.replace(tmp, TARGET)
            print(f"replaced probe={code}")
            return 0
        os.unlink(tmp)
        old = parse_env_file(TARGET)
        old_code = probe(old) if old is not None else "000"
        print(f"new_probe={code} old_probe={old_code}")
        return 0 if old_code not in ("407", "000") else 2
    except Exception as e:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
