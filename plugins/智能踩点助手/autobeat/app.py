"""The independent AutoBeat desktop application."""

from __future__ import annotations

import json
import logging
import os
import sys
import tempfile
from pathlib import Path

from dafenqi_shared.qt_theme import QT_STYLE
from dafenqi_shared.resources import initialize_log
from PySide6 import QtCore as C, QtGui as G, QtWidgets as W

from .analysis import ROOT
from .macos import follow_resolve_window, hide_dock_icon
from .resolve import (
    COLOR_NAMES, DEFAULT_COLORS, KIND_LABELS, ResolveError, connect, detection_clip,
    edit_markers, nodes_by_frame,
)

APP_NAME = "智能踩点助手"
COLORS = dict(zip(COLOR_NAMES, (
    "#568cf0", "#4bd5dd", "#60c981", "#f0c657", "#f06862", "#f096b5", "#ae85ee", "#f25fce",
    "#e99eac", "#c0a0eb", "#74bde9", "#75d2a9", "#dfdc70", "#dabb82", "#a78371", "#e8d8a9",
)))
COLOR_LABELS = dict(zip(COLOR_NAMES, (
    "蓝色", "青色", "绿色", "黄色", "红色", "粉色", "紫色", "玫红色",
    "玫瑰色", "淡紫色", "天蓝色", "薄荷色", "柠檬色", "沙色", "可可色", "奶油色",
)))
SENSITIVITY_LEVELS = (("很低", 15), ("低", 35), ("标准", 55), ("高", 75), ("很高", 95))
DENSITY_LEVELS = (("很疏", 15), ("较疏", 40), ("适中", 68), ("较密", 83), ("很密", 100))
OFFSET_LEVELS = (("提前 2 帧", -2), ("提前 1 帧", -1), ("原位", 0), ("延后 1 帧", 1), ("延后 2 帧", 2))
STYLE = QT_STYLE.replace("@CHECKMARK@", Path(__file__).with_name("checkmark.png").as_posix())

log = logging.getLogger("autobeat")


class Signals(C.QObject):
    success = C.Signal(object)
    failure = C.Signal(str)


class ResolveJob(C.QRunnable):
    def __init__(self, operation):
        super().__init__()
        self.operation = operation
        self.signals = Signals()

    @C.Slot()
    def run(self):
        try:
            self.signals.success.emit(self.operation(connect()))
        except Exception as exc:
            log.exception("Resolve operation failed")
            self.signals.failure.emit(str(exc))


class Window(W.QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle(APP_NAME)
        self.setMinimumWidth(540)
        self.resize(570, 450)
        self.settings = C.QSettings(str(ROOT / "settings.ini"), C.QSettings.Format.IniFormat)
        self.rpc = self.process = self.job_spec = None
        self.ref = self.undo = None
        self.nodes = []
        self.bpm = None
        self.detected = None
        self.music_details = {}
        self.closing = False
        self.cancelled = False

        root = W.QWidget()
        layout = W.QVBoxLayout(root)
        layout.setContentsMargins(14, 14, 14, 12)
        layout.setSpacing(10)
        self.setCentralWidget(root)
        layout.addWidget(W.QLabel(APP_NAME, objectName="title"))
        self.context = W.QLabel("正在读取达芬奇工程…", objectName="context")
        self.context.setTextFormat(C.Qt.TextFormat.PlainText)
        self.context.setWordWrap(True)
        layout.addWidget(self.context)

        self.target = W.QLabel("在达芬奇时间线选中一段音乐。", objectName="muted")
        self.target.setTextFormat(C.Qt.TextFormat.PlainText)
        self.target.setWordWrap(True)
        layout.addWidget(self.target)

        controls = W.QFrame(objectName="sidebar")
        control_layout = W.QVBoxLayout(controls)
        control_layout.setContentsMargins(10, 10, 10, 10)
        control_layout.setSpacing(8)
        layout.addWidget(controls)

        self.identify = self.button("识别时间线", self.detect_now)
        self.identify.setObjectName("identifyTimeline")
        self.identify.setToolTip("快速检测达芬奇时间线选中音乐的小节重拍和普通节拍。")
        control_layout.addWidget(self.identify)
        self.cancel = self.button("取消检测", self.cancel_process)
        control_layout.addWidget(self.cancel)

        form = W.QFormLayout()
        form.setVerticalSpacing(8)
        self.sensitivity = self.levels(SENSITIVITY_LEVELS, self.settings.value("sensitivity", 55, int))
        self.sensitivity.setToolTip("灵敏度越高，保留的较弱普通节拍越多。")
        self.density = self.levels(DENSITY_LEVELS, self.settings.value("density", 68, int))
        self.offset = self.levels(OFFSET_LEVELS, self.settings.value("offsetFrames", 0, int))
        self.offset.setToolTip("按选中片段的时间线帧率整体移动拍点。")
        form.addRow("鼓点灵敏度", self.sensitivity)
        form.addRow("标记密度", self.density)
        form.addRow("节拍偏移", self.offset)
        control_layout.addLayout(form)
        for setting in (self.sensitivity, self.density, self.offset):
            setting.currentIndexChanged.connect(self.refresh_stats)
        control_layout.addWidget(W.QLabel("节拍类型"))
        self.filters = {}
        self.colors = {}
        for kind in KIND_LABELS:
            row = W.QHBoxLayout()
            check = W.QCheckBox(KIND_LABELS[kind])
            check.setChecked(self.settings.value(f"visible/{kind}", True, bool))
            check.toggled.connect(self.refresh_stats)
            dropdown = W.QComboBox()
            for name in COLOR_NAMES:
                tile = G.QPixmap(12, 12)
                tile.fill(G.QColor(COLORS[name]))
                dropdown.addItem(G.QIcon(tile), COLOR_LABELS[name], name)
            selected = self.settings.value(f"color/{kind}", DEFAULT_COLORS[kind])
            idx = dropdown.findData(selected)
            dropdown.setCurrentIndex(idx if idx >= 0 else dropdown.findData(DEFAULT_COLORS[kind]))
            dropdown.currentIndexChanged.connect(self.refresh_stats)
            row.addWidget(check, 1)
            row.addWidget(dropdown)
            control_layout.addLayout(row)
            self.filters[kind], self.colors[kind] = check, dropdown
        self.stats = W.QLabel(objectName="stat")
        self.stats.setWordWrap(True)
        layout.addWidget(self.stats)
        layout.addStretch()

        actions = W.QHBoxLayout()
        self.generate = self.button("生成标记", lambda: self.write("generate"), primary=True)
        self.update = self.button("更新标记", lambda: self.write("update"))
        self.update.setObjectName("updateMarkers")
        self.clear = self.button("清除插件标记", lambda: self.write("clear"))
        self.revert = self.button("撤销本次操作", lambda: self.write("undo"))
        self.clear.setToolTip("只清除本插件写入、且位于当前裁切范围内的片段标记。")
        for button in (self.generate, self.update, self.clear, self.revert):
            actions.addWidget(button)
        actions.addStretch()
        layout.addLayout(actions)
        self.status = W.QLabel("正在连接达芬奇…", objectName="status")
        self.status.setTextFormat(C.Qt.TextFormat.PlainText)
        self.status.setWordWrap(True)
        self.status.setMinimumHeight(38)
        layout.addWidget(self.status)

        self.refresh_stats()
        C.QTimer.singleShot(0, self.load_context)

    @staticmethod
    def levels(options, saved):
        field = W.QComboBox()
        for label, value in options:
            field.addItem(label, value)
        nearest = min(range(len(options)), key=lambda index: abs(options[index][1] - saved))
        field.setCurrentIndex(nearest)
        return field

    def offset_seconds(self):
        return self.offset.currentData() / float(self.ref.fps) if self.ref else 0.0

    @staticmethod
    def button(title, action, primary=False):
        button = W.QPushButton(title)
        if primary:
            button.setObjectName("primary")
        button.clicked.connect(action)
        return button

    def message(self, text):
        self.status.setText(text)

    def update_controls(self, *_):
        idle = self.process is None and self.rpc is None
        self.identify.setEnabled(idle)
        self.cancel.setVisible(self.process is not None)
        self.cancel.setEnabled(self.process is not None and not self.cancelled)
        self.generate.setEnabled(idle and self.ref is not None and bool(self.preview_nodes()))
        self.update.setEnabled(self.generate.isEnabled())
        self.clear.setEnabled(idle and self.ref is not None)
        self.revert.setEnabled(idle and self.undo is not None and self.ref == self.undo.reference)

    def run_resolve(self, operation, on_done, message):
        if self.rpc or self.process:
            return
        self.message(message)
        task = ResolveJob(operation)
        self.rpc = task
        self.update_controls()

        self.resolve_callback = on_done
        task.signals.success.connect(self.resolve_success, C.Qt.ConnectionType.QueuedConnection)
        task.signals.failure.connect(self.resolve_failure, C.Qt.ConnectionType.QueuedConnection)
        C.QThreadPool.globalInstance().start(task)

    @C.Slot(object)
    def resolve_success(self, data):
        self.rpc = None
        self.resolve_callback(data)
        self.update_controls()

    @C.Slot(str)
    def resolve_failure(self, error):
        self.rpc = None
        self.message(error)
        self.update_controls()

    def load_context(self):
        def ready(result):
            self.use_timeline_target(result)
            if self.ref is None:
                self.message("请在达芬奇时间线中选中一段音乐。")
            else:
                self.message("点击「识别时间线」检测选中片段的拍点。")

        self.run_resolve(lambda app: detection_clip(app, allow_empty=True), ready,
                         "正在读取达芬奇时间线的选中片段…")

    def use_timeline_target(self, result):
        context, target, track_name = result
        self.context.setText(f"工程  {context.project}     ·     时间线  {context.timeline}")
        if self.ref != target:
            self.clear_preview()
            self.ref = target
        if target is None:
            self.target.setText("在达芬奇时间线选中一段音乐。")
            self.target.setToolTip("")
        else:
            track = f"A{target.track}" + (f" · {track_name}" if track_name else "")
            self.target.setText(f"{track}     ·     {target.name}")
            self.target.setToolTip(target.name)

    def clear_preview(self):
        self.ref = None
        self.nodes.clear()
        self.bpm = None
        self.detected = None
        self.music_details = {}
        self.refresh_stats()

    def run_process(self):
        if self.process or self.rpc or not self.ref:
            return
        ref = self.ref
        jobs = ROOT / "cache" / "jobs"
        jobs.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=jobs, suffix=".json", delete=False) as file:
            self.job_spec = Path(file.name)
            json.dump(dict(path=ref.path, inode=ref.inode, size=ref.size, mtime_ns=ref.mtime_ns,
                           start=ref.source_start, duration=ref.duration, stream=ref.stream), file, ensure_ascii=False)
        self.cancelled = False
        process = C.QProcess(self)
        self.process = process
        process.setWorkingDirectory(str(Path(__file__).resolve().parent.parent))
        env = C.QProcessEnvironment.systemEnvironment()
        env.insert("AUTOBEAT_HOME", str(ROOT))
        env.insert("NUMBA_CACHE_DIR", str(ROOT / "cache" / "numba"))
        process.setProcessEnvironment(env)
        process.setProgram(sys.executable)
        process.setArguments(["-m", "autobeat.analysis", str(self.job_spec)])
        process.finished.connect(lambda exit_code, _: self.process_done(process, exit_code))
        process.errorOccurred.connect(lambda reason: self.process_error(process, reason))
        process.start()
        self.message("正在快速检测节拍…")
        self.update_controls()

    def detect_now(self):
        def ready(result):
            self.use_timeline_target(result)
            self.run_process()

        self.run_resolve(detection_clip, ready, "正在读取达芬奇时间线的最新选中片段…")

    def cancel_process(self):
        if not self.process:
            return
        task = self.process
        self.cancelled = True
        self.message("正在取消…")
        task.terminate()
        C.QTimer.singleShot(1200, lambda: task.kill() if self.process is task else None)
        self.update_controls()

    def process_error(self, process, reason):
        if reason == C.QProcess.ProcessError.FailedToStart:
            self.process_done(process, 1)

    def process_done(self, process, code):
        if self.process is not process:
            return
        self.process = None
        if self.job_spec:
            self.job_spec.unlink(missing_ok=True)
            self.job_spec = None
        out = bytes(process.readAllStandardOutput()).decode("utf-8", errors="replace").strip()
        err = bytes(process.readAllStandardError()).decode("utf-8", errors="replace")
        process.deleteLater()
        if self.closing:
            return
        if self.cancelled:
            self.message("已取消。")
        else:
            try:
                data = json.loads(out)
                if code or "error" in data:
                    raise RuntimeError(data.get("error", "音乐分析进程异常退出。"))
                self.show_result(data)
            except Exception as exc:
                log.error("Beat detection failed: %s\n%s", str(exc), err)
                self.message(f"分析未完成 · {exc}")
        self.update_controls()

    def show_result(self, data):
        self.nodes = list(data["nodes"])
        self.bpm, self.detected = data["bpm"], data["model_beats"]
        self.music_details = {
            "key": data.get("music", {}).get("key"),
            "beats_per_bar": data.get("beats_per_bar"),
        }
        self.refresh_stats()
        self.message("分析完成。可调整拍点设置，然后点击「生成标记」。"
                     if self.nodes else "分析已完成，当前音乐未读出可用拍点。")

    def preview_nodes(self):
        if not self.ref:
            return []
        threshold = max(0, (75 - self.sensitivity.currentData()) / 200)
        density = self.density.currentData() / 100
        beat_gap = 0.035 + (1 - density) ** 2 * 0.5
        offset = self.offset_seconds()
        last = {}
        result = []
        for node in sorted(self.nodes, key=lambda item: item["time"]):
            kind = node["kind"]
            position = node["time"] + offset
            if not self.filters[kind].isChecked() or not 0 <= position < self.ref.duration:
                continue
            if kind == "beat" and not node.get("manual"):
                if node["strength"] < threshold or position - last.get(kind, -1000) < beat_gap:
                    continue
            last[kind] = position
            result.append({**node, "time": position})
        visible = nodes_by_frame(self.ref, result)
        return sorted(visible.values(), key=lambda node: node["time"])

    def refresh_stats(self, *_):
        bpm = f"{self.bpm:.1f}" if self.bpm is not None else "—"
        detected = self.detected if self.detected is not None else '—'
        beats_per_bar = self.music_details.get("beats_per_bar")
        unknown = "—" if self.detected is None else "不确定"
        meter = f"每小节 {beats_per_bar} 拍" if beats_per_bar else f"拍号 {unknown}"
        key = (self.music_details.get("key") or unknown).replace(" major", " 大调").replace(" minor", " 小调")
        self.stats.setText(f"BPM {bpm}   ·   {meter}   ·   KEY {key}   ·   拍点 {detected} / 待写入 {len(self.preview_nodes())}")
        self.update_controls()

    def write(self, operation):
        if not self.ref:
            return
        reference, undo = self.ref, self.undo
        palette = {kind: field.currentData() for kind, field in self.colors.items()}
        nodes = self.preview_nodes()

        def completed(result):
            transaction, text = result
            if transaction is not None or operation == "undo":
                self.undo = transaction
            self.message(text)
        def write_selected(app):
            _, selected, _ = detection_clip(app)
            if selected != reference:
                raise ResolveError("时间线选中的音乐已改变，请点击「识别时间线」后再操作标记。")
            return edit_markers(app, reference, operation, nodes, palette, undo)

        self.run_resolve(write_selected, completed, "正在写入并回读达芬奇片段标记…")

    def closeEvent(self, event):
        if self.rpc:
            self.message("正在核对达芬奇操作，完成后可以关闭。")
            event.ignore()
            return
        self.closing = True
        if self.process:
            process = self.process
            process.terminate()
            if not process.waitForFinished(1000):
                process.kill()
                process.waitForFinished(1000)
        self.settings.setValue("sensitivity", self.sensitivity.currentData())
        self.settings.setValue("density", self.density.currentData())
        self.settings.setValue("offsetFrames", self.offset.currentData())
        for kind in self.filters:
            self.settings.setValue(f"visible/{kind}", self.filters[kind].isChecked())
            self.settings.setValue(f"color/{kind}", self.colors[kind].currentData())
        self.settings.sync()
        event.accept()


def main():
    initialize_log(ROOT / "autobeat.log")
    if sys.platform == "darwin":
        # Keep the auxiliary window without a separate Dock entry.
        C.QCoreApplication.setAttribute(C.Qt.ApplicationAttribute.AA_PluginApplication)
    app = W.QApplication(sys.argv)
    hide_dock_icon()
    app.setApplicationName(APP_NAME)
    app.setApplicationDisplayName(APP_NAME)
    icon = G.QIcon(str(Path(__file__).with_name("icon.png")))
    app.setWindowIcon(icon)
    app.setStyle("Fusion")
    app.setStyleSheet(STYLE)
    lock = C.QLockFile(str(ROOT / "app.lock"))
    lock.setStaleLockTime(0)
    if not lock.tryLock(0):
        W.QMessageBox.information(None, APP_NAME, "智能踩点助手窗口已打开。")
        return 0
    window = Window()
    window.setWindowIcon(icon)
    window.show()
    follow_resolve_window(window)
    window.raise_()
    window.activateWindow()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
