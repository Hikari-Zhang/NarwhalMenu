#!/usr/bin/python3 -I
"""One-time local, read-only Narwhal Cloud check. Never prints raw API payloads."""
import getpass
import http.client
import json
import math
import sys
import warnings
from datetime import datetime, timezone, timedelta
from uuid import UUID

HOST = "api.fuckip.me"
PAGE_SIZE = 20
STATES = dict(creating="创建中", running="运行中", stopped="已停止",
              starting="启动中", stopping="停止中", restarting="重启中",
              reinstalling="重装中", error="异常")


class CheckError(Exception):
    pass


def fetch(key, page):
    if type(page) is not int or page < 0:
        raise CheckError("页码不正确。")
    route = "/user/me" if page == 0 else f"/vms?page={page}&page_size={PAGE_SIZE}"
    conn = http.client.HTTPSConnection(HOST, timeout=15)
    try:
        conn.request("GET", "/api/v1" + route, headers={
            "Authorization": "Bearer " + key, "Accept": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            reason = {401: "授权未通过，请检查现有密钥。", 403: "无权限读取。",
                      429: "已限流，请稍后再试。"}.get(response.status, "未取得数据。")
            raise CheckError(f"HTTP {response.status}，{reason}")
        obj = json.loads(response.read(8 * 1024 * 1024))
        if not isinstance(obj, dict) or obj.get("code") != 0 or not isinstance(obj.get("data"), dict):
            code = obj.get("code") if isinstance(obj, dict) else None
            raise CheckError("接口未返回预期数据。" + (f"业务码 {code}" if type(code) is int else ""))
        return obj["data"]
    finally:
        conn.close()


def collect(read):
    rows, page, total = {}, 1, None
    while True:
        data = read(page)
        items, count = data.get("vms"), data.get("total")
        if type(count) is not int or count < 0 or data.get("page") != page:
            raise CheckError("分页信息异常，请重新核对。")
        if total is None:
            total = count
        if total != count or not isinstance(items, list):
            raise CheckError("列表变动或结构异常，未完成全量校验。")
        for vm in items:
            if not isinstance(vm, dict):
                raise CheckError("实例格式异常。")
            uid = UUID(str(vm.get("id")))
            if uid in rows:
                raise CheckError("分页存在重复实例，未完成全量校验。")
            rows[uid] = {k: vm.get(k) for k in (
                "status", "cpu_pct", "ram_mb", "ram_used_mb", "monthly_traffic_gb",
                "monthly_traffic_in", "monthly_traffic_out", "price_monthly",
                "expires_at", "auto_renew")}
        if len(rows) == total:
            return rows
        if not items or len(rows) > total:
            raise CheckError("实例总数与实际条目不符，未完成全量校验。")
        page += 1


def number(n):
    return type(n) in (float, int) and math.isfinite(n)


def show(n, unit=""):
    return f"{n}{unit}" if number(n) else "未知"


def money(n):
    return f"${n:.2f}" if number(n) else "未知"


def expiration(n):
    if not number(n) or n <= 0:
        return "未知"
    if n >= 10**12:
        n /= 1000
    return datetime.fromtimestamp(n, timezone(timedelta(hours=8))).strftime("%Y-%m-%d %H:%M:%S")


def summary(rows, balance):
    running = sum(row["status"] == "running" for row in rows.values())
    lines = [f"共 {len(rows)} 台，运行中 {running} 台，可用余额 {money(balance)}"]
    for uid, vm in rows.items():
        mem, used = vm["ram_mb"], vm["ram_used_mb"]
        pct = f" ({used / mem:.0%})" if number(mem) and mem > 0 and number(used) else ""
        auto = "开启" if vm["auto_renew"] is True else "关闭" if vm["auto_renew"] is False else "未知"
        limit = vm["monthly_traffic_gb"]
        lines += [f"\n{str(uid)[:8]}  {STATES.get(vm['status'], '未知')}  CPU {show(vm['cpu_pct'], '%')}",
                  f"内存 {show(used)} / {show(mem, ' MB')}{pct}",
                  f"月流量上限 {'不限' if limit == 0 else show(limit, ' GB')}",
                  f"月入站 / 出站（原始数值，单位待核对） {show(vm['monthly_traffic_in'])} / {show(vm['monthly_traffic_out'])}",
                  f"续费月价 {money(vm['price_monthly'])}  自动续费 {auto}",
                  f"到期时间（UTC+8） {expiration(vm['expires_at'])}"]
    return "\n".join(lines)


def main():
    if not sys.stdin.isatty():
        print("请直接在本机终端启动，不接受管道或命令行密钥。")
        return 1
    print("独角鲸云只读核验  ·  仅向 https://api.fuckip.me 读取实例列表和账户概览。")
    print("不写入文件，不打印密钥、完整 ID、IP 或登录凭据。回车留空即可退出。")
    warnings.simplefilter("error", getpass.GetPassWarning)
    try:
        key = getpass.getpass("输入已有 API Key（输入隐藏） ").strip()
        if not key:
            return 0
        if not key.isascii() or not key.isprintable() or " " in key:
            raise CheckError("密钥格式异常，请只输入密钥本身。")
        rows = collect(lambda page: fetch(key, page))
        try:
            balance = fetch(key, 0).get("available_balance")
        except Exception:
            balance = None
            print("账户概览未读取成功，以下只展示实例信息。")
        print(summary(rows, balance))
        return 0
    except (KeyboardInterrupt, EOFError):
        print("\n已取消。")
    except CheckError as err:
        print(err)
    except Exception:
        print("未能完成核验，请检查终端、网络及接口返回格式。")
    return 1


if __name__ == "__main__":
    result = main()
    if sys.stdin.isatty():
        try:
            input("\n按回车键关闭。")
        except (KeyboardInterrupt, EOFError):
            pass
    sys.exit(result)
