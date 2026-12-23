#!/usr/bin/env python3
"""Sync all SystemVerilog RTL files into docs/01_axi_master_arch.html."""

import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
HTML_PATH = ROOT / "docs" / "01_axi_master_arch.html"

RTL_FILES = {
    "top":        "rtl/master/axi4_master_top.sv",
    "frontend":   "rtl/master/axi_dma_frontend.sv",
    "wr_core":    "rtl/master/axi4_wr_core.sv",
    "rd_core":    "rtl/master/axi4_rd_core.sv",
    "skid_stg":   "rtl/master/axi4_skid_stage.sv",
    "wr_sb":      "rtl/master/axi_wr_scoreboard.sv",
    "rd_rob":     "rtl/master/axi_read_rob.sv",
    "fifo":       "rtl/common/axi_fwft_fifo.sv",
    "split":      "rtl/master/axi_burst_splitter.sv",
    "realign":    "rtl/master/axi_byte_realigner.sv",
    "rd_realign": "rtl/master/axi_rd_byte_realigner.sv",
    "merger":     "rtl/master/axi_macro_done_merger.sv",
    "guard":      "rtl/master/axi_sys_guard.sv",
    "skid":       "rtl/common/axi_skid_slice.sv",
}


def main() -> int:
    sources = {}
    for key, rel in RTL_FILES.items():
        path = ROOT / rel
        if not path.exists():
            print(f"[ERROR] Missing RTL file: {path}", file=sys.stderr)
            return 1
        sources[key] = path.read_text(encoding="utf-8").rstrip("\n")

    html = HTML_PATH.read_text(encoding="utf-8")
    start_marker = "const RTL_SOURCES = "
    end_marker = (
        "\n\n// =============================================================================\n"
        "// 1. 全阶段节点元数据"
    )
    if start_marker not in html or end_marker not in html:
        print("[ERROR] Could not locate RTL_SOURCES markers in HTML.", file=sys.stderr)
        return 1

    s_idx = html.index(start_marker)
    e_idx = html.index(end_marker)
    payload = json.dumps(sources, ensure_ascii=False).replace("</script>", "<\\/script>")
    updated = html[:s_idx] + start_marker + payload + ";" + html[e_idx:]
    HTML_PATH.write_text(updated, encoding="utf-8")

    print(f"[OK] Synced {len(sources)} RTL files into {HTML_PATH.relative_to(ROOT)}")

    if shutil.which("node"):
        m = re.search(r"<script>(.*)</script>", updated, re.S)
        if m:
            with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False) as tf:
                tf.write(m.group(1))
                js_path = tf.name
            res = subprocess.run(["node", "--check", js_path], capture_output=True, text=True)
            pathlib.Path(js_path).unlink(missing_ok=True)
            if res.returncode != 0:
                print(f"[ERROR] JS syntax check failed:\n{res.stderr}", file=sys.stderr)
                return res.returncode
            print("[OK] HTML inline JS syntax verified via node --check")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
