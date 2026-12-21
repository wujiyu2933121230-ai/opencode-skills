#!/usr/bin/env python3
"""
probe-resource-stats.py
Extract host resource utilization stats (Current/Default, Average, Max, Min)
from an optional SQLite monitor database (tables: monitor_bases, monitor_networks,
monitor_ios) passed via --db / MONITOR_DB; fall back to live snapshot commands
when no database is available.
"""

import os
import sqlite3

def fmt_time(ts_str):
    if not ts_str:
        return "-"
    return ts_str.split(".")[0]

def probe_monitor_db(db_path):
    if not os.path.exists(db_path):
        return None
    conn = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)
        c = conn.cursor()

        # Check records
        c.execute("SELECT count(*), min(created_at), max(created_at) FROM monitor_bases;")
        cnt, start_t, end_t = c.fetchone()
        if not cnt:
            return None

        # Base stats
        c.execute("SELECT AVG(cpu), MAX(cpu), MIN(cpu) FROM monitor_bases")
        cpu_avg, cpu_max, cpu_min = c.fetchone()
        c.execute("SELECT created_at, cpu FROM monitor_bases ORDER BY cpu DESC LIMIT 1")
        cpu_max_row = c.fetchone()
        c.execute("SELECT created_at, cpu FROM monitor_bases ORDER BY cpu ASC LIMIT 1")
        cpu_min_row = c.fetchone()

        c.execute("SELECT AVG(memory), MAX(memory), MIN(memory) FROM monitor_bases")
        mem_avg, mem_max, mem_min = c.fetchone()
        c.execute("SELECT created_at, memory FROM monitor_bases ORDER BY memory DESC LIMIT 1")
        mem_max_row = c.fetchone()
        c.execute("SELECT created_at, memory FROM monitor_bases ORDER BY memory ASC LIMIT 1")
        mem_min_row = c.fetchone()

        c.execute("""
            SELECT AVG(cpu_load1), MAX(cpu_load1), MIN(cpu_load1),
                   AVG(cpu_load5), MAX(cpu_load5), MIN(cpu_load5),
                   AVG(cpu_load15), MAX(cpu_load15), MIN(cpu_load15),
                   AVG(load_usage), MAX(load_usage), MIN(load_usage)
            FROM monitor_bases
        """)
        load_stats = c.fetchone()

        c.execute("SELECT created_at, cpu, memory, load_usage, cpu_load1, cpu_load5, cpu_load15 FROM monitor_bases ORDER BY id DESC LIMIT 1")
        latest_base = c.fetchone()

        # Network (eth0 or all)
        c.execute('SELECT AVG(down), MAX(down), MIN(down), AVG(up), MAX(up), MIN(up) FROM monitor_networks WHERE name="eth0"')
        net_stats = c.fetchone()
        if not net_stats or net_stats[0] is None:
            c.execute('SELECT AVG(down), MAX(down), MIN(down), AVG(up), MAX(up), MIN(up) FROM monitor_networks WHERE name="all"')
            net_stats = c.fetchone()
            net_iface = "all"
        else:
            net_iface = "eth0"

        c.execute(f'SELECT created_at, down FROM monitor_networks WHERE name="{net_iface}" ORDER BY down DESC LIMIT 1')
        net_down_max = c.fetchone()
        c.execute(f'SELECT created_at, up FROM monitor_networks WHERE name="{net_iface}" ORDER BY up DESC LIMIT 1')
        net_up_max = c.fetchone()
        c.execute(f'SELECT down, up FROM monitor_networks WHERE name="{net_iface}" ORDER BY id DESC LIMIT 1')
        net_latest = c.fetchone()

        # Disk IO (vda or all)
        c.execute('SELECT AVG(read), MAX(read), MIN(read), AVG(write), MAX(write), MIN(write) FROM monitor_ios WHERE name="vda"')
        io_stats = c.fetchone()
        if not io_stats or io_stats[0] is None:
            c.execute('SELECT AVG(read), MAX(read), MIN(read), AVG(write), MAX(write), MIN(write) FROM monitor_ios WHERE name="all"')
            io_stats = c.fetchone()
            io_dev = "all"
        else:
            io_dev = "vda"

        c.execute(f'SELECT created_at, read FROM monitor_ios WHERE name="{io_dev}" ORDER BY read DESC LIMIT 1')
        io_read_max = c.fetchone()
        c.execute(f'SELECT created_at, write FROM monitor_ios WHERE name="{io_dev}" ORDER BY write DESC LIMIT 1')
        io_write_max = c.fetchone()
        c.execute(f'SELECT read, write FROM monitor_ios WHERE name="{io_dev}" ORDER BY id DESC LIMIT 1')
        io_latest = c.fetchone()

        return {
            "count": cnt,
            "start": fmt_time(start_t),
            "end": fmt_time(end_t),
            "cpu": {"latest": latest_base[1], "avg": cpu_avg, "max": cpu_max, "max_t": fmt_time(cpu_max_row[0]), "min": cpu_min, "min_t": fmt_time(cpu_min_row[0])},
            "mem": {"latest": latest_base[2], "avg": mem_avg, "max": mem_max, "max_t": fmt_time(mem_max_row[0]), "min": mem_min, "min_t": fmt_time(mem_min_row[0])},
            "load1": {"latest": latest_base[4], "avg": load_stats[0], "max": load_stats[1], "min": load_stats[2]},
            "load5": {"latest": latest_base[5], "avg": load_stats[3], "max": load_stats[4], "min": load_stats[5]},
            "load15": {"latest": latest_base[6], "avg": load_stats[6], "max": load_stats[7], "min": load_stats[8]},
            "load_usage": {"latest": latest_base[3], "avg": load_stats[9], "max": load_stats[10], "min": load_stats[11]},
            "net": {
                "iface": net_iface,
                "down": {"latest": net_latest[0] if net_latest else 0, "avg": net_stats[0] or 0, "max": net_stats[1] or 0, "max_t": fmt_time(net_down_max[0]) if net_down_max else "-", "min": net_stats[2] or 0},
                "up": {"latest": net_latest[1] if net_latest else 0, "avg": net_stats[3] or 0, "max": net_stats[4] or 0, "max_t": fmt_time(net_up_max[0]) if net_up_max else "-", "min": net_stats[5] or 0}
            },
            "io": {
                "dev": io_dev,
                "read_kb": {"latest": (io_latest[0] or 0)/1024, "avg": (io_stats[0] or 0)/1024, "max": (io_stats[1] or 0)/1024, "max_t": fmt_time(io_read_max[0]) if io_read_max else "-", "min": (io_stats[2] or 0)/1024},
                "write_kb": {"latest": (io_latest[1] or 0)/1024, "avg": (io_stats[3] or 0)/1024, "max": (io_stats[4] or 0)/1024, "max_t": fmt_time(io_write_max[0]) if io_write_max else "-", "min": (io_stats[5] or 0)/1024}
            }
        }
    except Exception:
        return None
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass

def main():
    import argparse
    ap = argparse.ArgumentParser(description="Summarize resource metrics from an optional SQLite monitor DB")
    ap.add_argument("--db", default=os.environ.get("MONITOR_DB", ""),
                    help="path to SQLite monitor DB (or set MONITOR_DB)")
    args = ap.parse_args()
    m = probe_monitor_db(args.db) if args.db else None
    if m:
        print(f"统计范围: 连续采样 {m['count']} 次 ({m['start']} 至 {m['end']})")
        print(f"CPU使用率: 默认(当前)={m['cpu']['latest']:.2f}%, 平均={m['cpu']['avg']:.2f}%, 最高={m['cpu']['max']:.2f}% ({m['cpu']['max_t']}), 最低={m['cpu']['min']:.2f}%")
        print(f"内存使用率: 默认(当前)={m['mem']['latest']:.2f}%, 平均={m['mem']['avg']:.2f}%, 最高={m['mem']['max']:.2f}% ({m['mem']['max_t']}), 最低={m['mem']['min']:.2f}%")
        print(f"系统负载: 默认(当前)={m['load1']['latest']:.2f} / {m['load5']['latest']:.2f} / {m['load15']['latest']:.2f}, 平均={m['load1']['avg']:.2f} / {m['load5']['avg']:.2f} / {m['load15']['avg']:.2f}, 最高峰值Load1={m['load1']['max']:.2f}")
        print(f"公网下行(KB/s): 默认={m['net']['down']['latest']:.2f}, 平均={m['net']['down']['avg']:.2f}, 最高={m['net']['down']['max']:.2f} ({m['net']['down']['max_t']}), 最低={m['net']['down']['min']:.2f}")
        print(f"公网上行(KB/s): 默认={m['net']['up']['latest']:.2f}, 平均={m['net']['up']['avg']:.2f}, 最高={m['net']['up']['max']:.2f} ({m['net']['up']['max_t']}), 最低={m['net']['up']['min']:.2f}")
        print(f"磁盘写入(KB/s): 默认={m['io']['write_kb']['latest']:.2f}, 平均={m['io']['write_kb']['avg']:.2f}, 最高={m['io']['write_kb']['max']:.2f} ({m['io']['write_kb']['max_t']}), 最低={m['io']['write_kb']['min']:.2f}")
        print(f"磁盘读取(KB/s): 默认={m['io']['read_kb']['latest']:.2f}, 平均={m['io']['read_kb']['avg']:.2f}, 最高={m['io']['read_kb']['max']:.2f} ({m['io']['read_kb']['max_t']}), 最低={m['io']['read_kb']['min']:.2f}")
    else:
        print("未检测到监控时序库（可设置 MONITOR_DB 或 --db）；请用 uptime / free / df / ps 采集实时指标。")

if __name__ == "__main__":
    main()
