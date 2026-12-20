import Foundation

/// 渲染器只接收已整理的回放事件，无需访问会话文件或运行日志。
extension AppAgentToolReplay {
    static func html(for turns: [Turn]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(turns), as: UTF8.self)
            .replacingOccurrences(of: "<", with: #"\u003c"#)
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'">
        <title>AppAgent 工具事件回放</title>
        <style>
        :root {
            color-scheme: light dark;
            font: 16px/1.55 system-ui;
        }
        body {
            max-width: 54rem;
            margin: 2rem auto;
            padding: 0 1rem;
        }
        h1 {
            font-size: 1.65rem;
            margin-bottom: .4rem;
        }
        h2 {
            font-size: 1.1rem;
            margin-bottom: .35rem;
        }
        p {
            margin: .4rem 0 1rem;
        }
        select, button, input {
            font: inherit;
        }
        select, button {
            padding: .35rem .6rem;
        }
        .controls {
            display: flex;
            flex-wrap: wrap;
            align-items: center;
            gap: .5rem;
            margin: .8rem 0;
        }
        #position {
            font-variant-numeric: tabular-nums;
            min-width: 5ch;
        }
        #progress {
            flex: 1 1 9rem;
        }
        .orders {
            display: grid;
            grid-template-columns: repeat(2, minmax(0, 1fr));
            gap: 1rem;
        }
        section {
            border-top: 1px solid GrayText;
        }
        .sequence {
            overflow-wrap: anywhere;
        }
        code {
            font-size: .95rem;
        }
        table {
            width: 100%;
            border-collapse: collapse;
        }
        th, td {
            padding: .3rem .5rem;
            text-align: left;
            vertical-align: top;
            border-bottom: 1px solid GrayText;
        }
        td {
            overflow-wrap: anywhere;
        }
        [hidden] {
            display: none !important;
        }
        </style>
        </head>
        <body>
        <h1>AppAgent 工具事件回放</h1>
        <p>回放只显示记录，不执行工具。</p>
        <p id="empty" hidden>本次导出没有可回放的工具事件。</p>
        <main id="replay" hidden>
        <label for="turn">轮次记录</label>
        <select id="turn"></select>
        <p id="source"></p>
        <div class="controls">
          <button type="button" id="previous">上一步</button>
          <button type="button" id="next">下一步</button>
          <input id="progress" type="range" min="0" value="0" aria-label="回放进度">
          <output id="position" for="progress"></output>
        </div>
        <p id="termination" role="status"></p>
        <div class="orders">
          <section><h2>发起顺序</h2><p class="sequence"><code id="started"></code></p></section>
          <section><h2>返回顺序</h2><p class="sequence"><code id="returned"></code></p></section>
        </div>
        <table>
          <thead><tr><th scope="col">顺序</th><th scope="col">事件</th><th scope="col">调用 ID</th></tr></thead>
          <tbody id="events"></tbody>
        </table>
        </main>
        <script type="application/json" id="tool-replay-data">\(json)</script>
        <script>
        "use strict";
        const byID = id => document.getElementById(id);
        const turns = JSON.parse(byID("tool-replay-data").textContent);
        const turnSelect = byID("turn");
        const progress = byID("progress");
        const previous = byID("previous");
        const next = byID("next");
        const terminationLabels = {
          answered: "已回答", empty: "空回复", cancelled: "已取消",
          failed: "失败", interrupted: "上次中断", noTerminalEvent: "缺少终止事件，已兜底"
        };
        function row(values) {
          const tr = document.createElement("tr");
          for (const value of values) {
            const cell = tr.insertCell();
            cell.textContent = value;
          }
          return tr;
        }
        function render() {
          const turn = turns[Number(turnSelect.value)];
          const step = Number(progress.value);
          const visibleEvents = turn.events.slice(0, step);
          const reachedEnd = step > turn.events.length && turn.termination;
          const rows = visibleEvents.map((event, index) =>
            row([index + 1, (event.batch ? "批次 " + event.batch + " · " : "") +
              (event.kind === "started" ? "发起" : event.isError ? "返回失败" : "返回") + (event.truncated ? " · 已截断" : ""), event.callID]));
          if (reachedEnd) rows.push(row([rows.length + 1, "终止 · " + terminationLabels[turn.termination], ""]));
          byID("events").replaceChildren(...rows);
          for (const kind of ["started", "returned"]) {
            byID(kind).textContent = visibleEvents.filter(event => event.kind === kind)
              .map(event => event.callID).join(" → ") || "—";
          }
          byID("termination").textContent = reachedEnd
            ? "终止原因：" + terminationLabels[turn.termination]
            : step === Number(progress.max) && !turn.termination ? "导出时尚无终止记录" : "终止原因尚未播放";
          byID("position").textContent = step + " / " + progress.max;
          previous.disabled = step === 0;
          next.disabled = step === Number(progress.max);
        }
        function selectTurn() {
          const turn = turns[Number(turnSelect.value)];
          const saved = turn.events[0].batch != null;
          const starts = turn.events.filter(event => event.kind === "started").length;
          const errors = turn.events.filter(event => event.isError).length;
          const truncated = turn.events.filter(event => event.truncated).length;
          byID("source").textContent = starts + " 次调用 · " + errors + " 条失败回执 · " + truncated + " 条截断记录。" + (saved
            ? "快照按批次排列，批内顺序不代表实际执行或返回顺序。"
            : "当前进程记录的实际工具事件顺序。");
          document.querySelectorAll(".orders h2").forEach((heading, index) => {
            heading.textContent = (index ? "返回" : "发起") + (saved ? "记录" : "顺序");
          });
          progress.max = turn.events.length + (turn.termination ? 1 : 0);
          progress.value = saved ? progress.max : 0;
          render();
        }
        if (turns.length === 0) {
          byID("empty").hidden = false;
        } else {
          turns.forEach((turn, index) => {
            turnSelect.add(new Option((turn.events[0].batch != null ? "快照 " : "实录 ") + (index + 1) + " · 第 " + turn.turn + " 轮", index));
          });
          byID("replay").hidden = false;
          turnSelect.selectedIndex = turns.length - 1;
          turnSelect.onchange = selectTurn;
          progress.oninput = render;
          previous.onclick = () => {
              progress.stepDown();
              render();
          };
          next.onclick = () => {
              progress.stepUp();
              render();
          };
          selectTurn();
        }
        </script>
        </body>
        </html>
        """
    }
}
