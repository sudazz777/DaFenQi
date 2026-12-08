"""The independent AutoBeat desktop application."""

from __future__ import annotations

import importlib.util
import json
import logging
import os
import sys
import tempfile
from pathlib import Path

import numpy as np
import pyqtgraph as pg
from dafenqi_shared.qt_theme import QT_STYLE
from dafenqi_shared.resources import initialize_log, model_root
from PySide6 import QtCore as C, QtGui as G, QtWidgets as W
from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer

from .analysis import DRUM_CHECKPOINT, ROOT
from .catalog import CATEGORIES
from .macos import follow_resolve_window, hide_dock_icon
from .resolve import (
    COLOR_NAMES, DEFAULT_COLORS, KIND_LABELS, ResolveError, color_by_section, connect, detection_clip,
    edit_markers, nodes_by_frame,
)

APP_NAME = "智能踩点助手"
MODE_NAMES = {"quick": "快速检测", "smart": "智能检测", "high": "高精度检测 · Demucs"}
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
LANES = {"downbeat": 0.88, "kick": 0.78, "beat": 0.68, "transient": 0.58, "turn": 0.98}
WAVE_SCROLL_STEPS = 1_000_000

STYLE = QT_STYLE.replace("@CHECKMARK@", Path(__file__).with_name("checkmark.png").as_posix())

log = logging.getLogger("autobeat")


def clock(seconds: float) -> str:
    value = max(0, int(seconds * 1000 + 0.5))
    return f"{value // 60000:02d}:{value // 1000 % 60:02d}.{value % 1000:03d}"


class TimeAxis(pg.AxisItem):
    def tickStrings(self, values, scale, spacing):
        return [clock(value)[:-1] if spacing < 1 else clock(value)[:-4] for value in values]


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
        self.setMinimumSize(940, 675)
        self.resize(1120, 740)
        self.settings = C.QSettings(str(ROOT / "settings.ini"), C.QSettings.Format.IniFormat)
        if not self.settings.contains("defaultProfile"):
            previous_colors = {"downbeat": "Yellow", "kick": "Cyan", "beat": "Pink",
                               "transient": "Fuchsia", "turn": "Red"}
            if (self.settings.value("mode") == "smart" and
                    all(self.settings.value(f"color/{kind}") == old for kind, old in previous_colors.items())):
                self.settings.remove("mode")
                self.settings.remove("color")
            self.settings.setValue("defaultProfile", 2)
        self.rpc = self.process = self.job_spec = None
        self.audio_path = None
        self.ref = self.undo = None
        self.nodes = []
        self.bpm = None
        self.detected = None
        self.analysis_mode = None
        self.music_details = {}
        self.selected_node = None
        self.closing = False
        self.cancelled = False
        self.player = QMediaPlayer(self)
        self.output = QAudioOutput(self)
        self.player.setAudioOutput(self.output)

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

        body = W.QHBoxLayout()
        body.setSpacing(10)
        controls = W.QFrame(objectName="sidebar")
        control_layout = W.QVBoxLayout(controls)
        control_layout.setContentsMargins(10, 10, 10, 10)
        control_layout.setSpacing(8)
        controls.setFixedWidth(244)
        body.addWidget(controls)

        self.identify = self.button("识别时间线", self.detect_now)
        self.identify.setObjectName("identifyTimeline")
        self.identify.setToolTip("检测达芬奇时间线选中音乐的拍点。")
        control_layout.addWidget(self.identify)
        self.cancel = self.button("取消检测", self.cancel_process)
        control_layout.addWidget(self.cancel)

        form = W.QFormLayout()
        form.setVerticalSpacing(8)
        self.mode = W.QComboBox()
        for key, title in MODE_NAMES.items():
            self.mode.addItem(title, key)
        model_ready = (model_root(ROOT) / "demucs" / DRUM_CHECKPOINT).is_file() and importlib.util.find_spec("demucs")
        if not model_ready:
            self.mode.model().item(2).setEnabled(False)
            self.mode.model().item(2).setToolTip("运行安装程序并选择安装 Demucs 后启用。")
        saved = self.mode.findData(self.settings.value("mode", "quick"))
        self.mode.setCurrentIndex(saved if saved in (0, 1) or (saved == 2 and model_ready) else 0)
        self.mode.setToolTip("快速检测输出小节重拍、普通节拍和节奏转折。智能和高精度检测额外输出低频鼓点和辅助瞬态。")
        form.addRow("检测模式", self.mode)
        self.sensitivity = self.levels(SENSITIVITY_LEVELS, self.settings.value("sensitivity", 55, int))
        self.density = self.levels(DENSITY_LEVELS, self.settings.value("density", 68, int))
        self.offset = self.levels(OFFSET_LEVELS, self.settings.value("offsetFrames", 0, int))
        self.offset.setToolTip("按选中片段的时间线帧率整体移动拍点。")
        form.addRow("鼓点灵敏度", self.sensitivity)
        form.addRow("标记密度", self.density)
        form.addRow("节拍偏移", self.offset)
        self.color_mode = W.QComboBox()
        self.color_mode.addItem("按歌曲节奏分段", "sections")
        self.color_mode.addItem("按拍点类型", "types")
        self.color_mode.setCurrentIndex(max(0, self.color_mode.findData(self.settings.value("colorMode", "sections"))))
        self.color_mode.setToolTip("按歌曲节奏分段时，同一段里的拍点同色。每遇到一个节奏转折就换一种颜色。")
        form.addRow("标记配色", self.color_mode)
        control_layout.addLayout(form)
        for setting in (self.sensitivity, self.density, self.offset, self.color_mode):
            setting.currentIndexChanged.connect(self.redraw_nodes)
        control_layout.addWidget(W.QLabel("节拍类型"))
        self.filters = {}
        self.colors = {}
        for kind in ("downbeat", "beat", "turn", "kick", "transient"):
            row = W.QHBoxLayout()
            check = W.QCheckBox(KIND_LABELS[kind])
            check.setChecked(self.settings.value(f"visible/{kind}", True, bool))
            check.toggled.connect(self.redraw_nodes)
            dropdown = W.QComboBox()
            for name in COLOR_NAMES:
                tile = G.QPixmap(12, 12)
                tile.fill(G.QColor(COLORS[name]))
                dropdown.addItem(G.QIcon(tile), COLOR_LABELS[name], name)
            selected = self.settings.value(f"color/{kind}", DEFAULT_COLORS[kind])
            idx = dropdown.findData(selected)
            dropdown.setCurrentIndex(idx if idx >= 0 else dropdown.findData(DEFAULT_COLORS[kind]))
            dropdown.currentIndexChanged.connect(self.redraw_nodes)
            row.addWidget(check, 1)
            row.addWidget(dropdown)
            control_layout.addLayout(row)
            self.filters[kind], self.colors[kind] = check, dropdown
        control_layout.addStretch()

        preview = W.QVBoxLayout()
        graph_bar = W.QHBoxLayout()
        self.stats = W.QLabel(objectName="stat")
        self.stats.setWordWrap(True)
        graph_bar.addWidget(self.stats, 1)
        self.zoom_in = self.button("放大", lambda: self.zoom(0.65))
        self.zoom_out = self.button("缩小", lambda: self.zoom(1.55))
        self.fit = self.button("适应", self.fit_wave)
        for widget in (self.zoom_in, self.zoom_out, self.fit):
            graph_bar.addWidget(widget)
        preview.addLayout(graph_bar)
        music_bar = W.QHBoxLayout()
        catalog = W.QVBoxLayout()
        catalog.setSpacing(4)
        self.tag_status = W.QLabel(objectName="context")
        self.tag_status.setWordWrap(True)
        catalog.addWidget(self.tag_status)
        self.tag_groups = W.QWidget()
        self.tag_groups.setToolTip("标签由本机从选中音乐估算，曲风也会参考文件自带标签。")
        groups = W.QVBoxLayout(self.tag_groups)
        groups.setContentsMargins(0, 0, 0, 0)
        groups.setSpacing(4)
        self.tag_rows = {}
        for group, name in CATEGORIES.items():
            row = W.QHBoxLayout()
            row.setSpacing(6)
            title = W.QLabel(name, objectName="context")
            title.setFixedWidth(34)
            row.addWidget(title)
            chips = [W.QLabel(objectName="catalogTag") for _ in range(3)]
            empty = W.QLabel("未识别", objectName="context")
            for widget in (*chips, empty):
                row.addWidget(widget)
            row.addStretch()
            groups.addLayout(row)
            self.tag_rows[group] = (chips, empty)
        catalog.addWidget(self.tag_groups)
        music_bar.addLayout(catalog, 1)
        self.copy_music = self.button("复制搜索词", self.copy_music_keywords)
        music_bar.addWidget(self.copy_music, alignment=C.Qt.AlignmentFlag.AlignTop)
        preview.addLayout(music_bar)
        self.show_music_details()
        self.plot = pg.PlotWidget(axisItems={"bottom": TimeAxis(orientation="bottom")},
                                  background="#171c24")
        self.plot.setMinimumHeight(220)
        self.plot.setMouseEnabled(x=True, y=False)
        self.plot.hideButtons()
        self.plot.showGrid(x=True, y=True, alpha=0.18)
        self.plot.setYRange(-1.05, 1.08, padding=0)
        self.plot.setXRange(0, 1, padding=0)
        self.plot.setMenuEnabled(False)
        self.plot.setToolTip("双击添加普通节拍。选中节点后可拖动蓝线，或按 Delete 删除。")
        self.wave = pg.PlotCurveItem(pen=pg.mkPen("#7daecb", width=1), connect="pairs", skipFiniteCheck=True)
        self.plot.addItem(self.wave)
        self.scatter = pg.ScatterPlotItem(pxMode=True, size=9)
        self.scatter.sigClicked.connect(self.node_clicked)
        self.plot.addItem(self.scatter)
        self.playhead = pg.InfiniteLine(pos=0, angle=90, pen=pg.mkPen("#f0eedf", width=1))
        self.playhead.setZValue(5)
        self.plot.addItem(self.playhead)
        self.drag = pg.InfiniteLine(pos=0, angle=90, movable=True,
                                    pen=pg.mkPen("#6ecaf1", width=2), hoverPen=pg.mkPen("#99def8", width=2))
        self.drag.setZValue(8)
        self.drag.sigPositionChangeFinished.connect(self.finish_drag)
        self.plot.addItem(self.drag)
        self.drag.hide()
        self.plot.scene().sigMouseClicked.connect(self.plot_click)
        preview.addWidget(self.plot, 1)
        self.wave_scroll = W.QScrollBar(C.Qt.Orientation.Horizontal, objectName="waveScroll")
        self.wave_scroll.setAccessibleName("浏览波形")
        self.wave_scroll.setToolTip("左右浏览放大的波形。")
        self.wave_scroll.hide()
        self.wave_scroll.valueChanged.connect(self.scroll_wave)
        self.plot.getViewBox().sigXRangeChanged.connect(self.sync_wave_scroll)
        preview.addWidget(self.wave_scroll)
        for key in (C.Qt.Key.Key_Delete, C.Qt.Key.Key_Backspace):
            shortcut = G.QShortcut(G.QKeySequence(key), self.plot)
            shortcut.setContext(C.Qt.ShortcutContext.WidgetWithChildrenShortcut)
            shortcut.activated.connect(self.delete_selected)

        transport = W.QHBoxLayout()
        self.play = self.button("播放", self.play_audio)
        self.pause = self.button("暂停", self.player.pause)
        self.stop = self.button("停止", self.player.stop)
        for button in (self.play, self.pause, self.stop):
            transport.addWidget(button)
        self.scrub = W.QSlider(C.Qt.Orientation.Horizontal)
        self.scrub.sliderMoved.connect(self.seek)
        self.scrub.actionTriggered.connect(lambda _: self.seek(self.scrub.sliderPosition()))
        transport.addWidget(self.scrub, 1)
        self.position = W.QLabel(f"{clock(0)} / {clock(0)}")
        transport.addWidget(self.position)
        transport.addWidget(W.QLabel("音量"))
        self.volume = W.QSlider(C.Qt.Orientation.Horizontal)
        self.volume.setRange(0, 100)
        self.volume.setValue(self.settings.value("volume", 75, int))
        self.volume.setFixedWidth(88)
        self.volume.valueChanged.connect(lambda value: self.output.setVolume(value / 100))
        self.output.setVolume(self.volume.value() / 100)
        transport.addWidget(self.volume)
        preview.addLayout(transport)

        body.addLayout(preview, 1)
        layout.addLayout(body, 1)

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

        self.player.positionChanged.connect(self.change_position)
        self.player.durationChanged.connect(self.change_duration)
        self.player.errorOccurred.connect(self.playback_error)
        self.player.playbackStateChanged.connect(self.update_controls)
        self.player.mediaStatusChanged.connect(self.update_controls)
        self.mode.currentIndexChanged.connect(self.update_controls)
        self.redraw_nodes()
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
        audio = self.audio_path is not None
        loaded = self.player.mediaStatus() in (
            QMediaPlayer.MediaStatus.LoadedMedia, QMediaPlayer.MediaStatus.BufferedMedia,
            QMediaPlayer.MediaStatus.BufferingMedia, QMediaPlayer.MediaStatus.EndOfMedia,
        )
        playing = self.player.playbackState() == QMediaPlayer.PlaybackState.PlayingState
        self.identify.setEnabled(idle)
        self.drag.setMovable(idle)
        self.mode.setEnabled(idle)
        self.color_mode.setEnabled(idle)
        by_type = self.color_mode.currentData() == "types"
        for color in self.colors.values():
            color.setVisible(by_type)
        detailed = (self.analysis_mode or self.mode.currentData()) != "quick"
        for kind in ("kick", "transient"):
            self.filters[kind].setEnabled(detailed)
            self.colors[kind].setEnabled(detailed)
        self.cancel.setVisible(self.process is not None)
        self.cancel.setEnabled(self.process is not None and not self.cancelled)
        for button in (self.zoom_in, self.zoom_out, self.fit):
            button.setEnabled(audio)
        self.play.setEnabled(audio and loaded and not playing)
        self.pause.setEnabled(playing)
        self.stop.setEnabled(audio and self.player.position() > 0 or playing)
        self.scrub.setEnabled(audio and self.player.duration() > 0)
        self.generate.setEnabled(idle and self.ref is not None and bool(self.preview_nodes()))
        self.update.setEnabled(self.generate.isEnabled())
        self.clear.setEnabled(idle and self.ref is not None)
        self.revert.setEnabled(idle and self.undo is not None and self.ref == self.undo.reference)
        self.copy_music.setEnabled(idle and bool(self.music_keywords()))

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
            elif self.audio_path is None:
                self.run_process("waveform")
            else:
                self.message("已同步达芬奇时间线的选中片段。")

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
        self.player.stop()
        self.player.setSource(C.QUrl())
        self.ref = None
        self.audio_path = None
        self.nodes.clear()
        self.bpm = None
        self.detected = None
        self.analysis_mode = None
        self.music_details = {}
        self.selected_node = None
        self.wave.setData([], [])
        self.plot.setXRange(0, 1, padding=0)
        self.sync_wave_scroll()
        self.show_music_details()
        self.redraw_nodes()

    def run_process(self, mode):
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
        env.insert("HF_HOME", str(ROOT / "cache" / "huggingface"))
        env.insert("HF_HUB_OFFLINE", "1")
        env.insert("TOKENIZERS_PARALLELISM", "false")
        process.setProcessEnvironment(env)
        process.setProgram(sys.executable)
        process.setArguments(["-m", "autobeat.analysis", mode, str(self.job_spec)])
        process.finished.connect(lambda exit_code, _: self.process_done(process, mode, exit_code))
        process.errorOccurred.connect(lambda reason: self.process_error(process, mode, reason))
        process.start()
        self.message("正在解码选中片段并生成波形…" if mode == "waveform"
                     else f"正在运行{MODE_NAMES[mode]}…")
        self.update_controls()

    def detect_now(self):
        mode = self.mode.currentData()

        def ready(result):
            self.use_timeline_target(result)
            self.run_process(mode)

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

    def process_error(self, process, mode, reason):
        if reason == C.QProcess.ProcessError.FailedToStart:
            self.process_done(process, mode, 1)

    def process_done(self, process, mode, code):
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
                if data.get("catalog_status") == "failed":
                    log.warning("Music tag analysis failed: %s", err.strip())
                self.show_result(data, mode)
            except Exception as exc:
                log.error("Analysis failed (%s): %s\n%s", mode, str(exc), err)
                self.message(f"分析未完成 · {exc}")
        self.update_controls()

    def show_result(self, data, mode):
        if self.audio_path != data["audio"]:
            with np.load(data["waveform"], allow_pickle=False) as waveform:
                times = np.repeat(waveform["time"], 2)
                extents = np.column_stack((waveform["minimum"], waveform["maximum"])).ravel()
                self.wave.setData(times, extents)
            self.audio_path = data["audio"]
            self.player.setSource(C.QUrl.fromLocalFile(self.audio_path))
            self.plot.getViewBox().setLimits(xMin=0, xMax=self.ref.duration, minXRange=min(0.05, self.ref.duration))
            self.fit_wave()
        if mode == "waveform":
            self.message("已载入波形。可试听，或点击「识别时间线」开始检测。")
        else:
            manual = [node for node in self.nodes if node.get("manual")]
            self.nodes = list(data["nodes"])
            for node in manual:
                self.nodes.append({**node, "id": len(self.nodes) + 1})
            self.bpm, self.detected = data["bpm"], data["model_beats"]
            self.analysis_mode = mode
            self.music_details = {
                "key": data.get("music", {}).get("key"),
                "beats_per_bar": data.get("beats_per_bar"),
                "tags": data.get("catalog_tags", {}),
                "tag_status": data.get("catalog_status"),
            }
            self.show_music_details()
            self.selected_node = None
            self.redraw_nodes()
            self.message("分析完成。可筛选或调整节点，再将预览写入所选音乐片段。"
                         if self.nodes else "分析已完成，当前音乐未读出可用拍点。")

    def show_music_details(self):
        tags = self.music_details.get("tags", {})
        status = self.music_details.get("tag_status")
        message = {
            "quick": "快速检测已生成拍点。曲风、情绪和乐器标签可在智能或高精度检测中使用。",
            "missing": "音乐标签是可选组件。安装时使用 --tags 添加曲风、情绪和乐器识别。",
            "failed": "音乐标签未能识别，可重新检测。",
        }.get(status, "")
        self.tag_status.setText(message)
        self.tag_status.setVisible(bool(message))
        self.tag_groups.setVisible(status == "ready" or any(tags.values()))
        for group, (chips, empty) in self.tag_rows.items():
            words = tags.get(group, [])
            empty.setVisible(not words)
            for index, chip in enumerate(chips):
                label = words[index] if index < len(words) else ""
                chip.setText(label)
                chip.setVisible(bool(label))

    def music_keywords(self):
        tags = self.music_details.get("tags", {})
        return " ".join(dict.fromkeys(word for group in CATEGORIES for word in tags.get(group, [])))

    def copy_music_keywords(self):
        W.QApplication.clipboard().setText(self.music_keywords())
        self.message("已复制音乐搜索词。")

    def preview_nodes(self):
        if not self.ref:
            return []
        threshold = 0.82 - self.sensitivity.currentData() * 0.0065
        density = self.density.currentData() / 100
        auxiliary_gap = 0.070 + (1 - density) * 0.44
        beat_gap = 0.035 + (1 - density) ** 2 * 0.5
        offset = self.offset_seconds()
        last = {}
        result = []
        for node in sorted(self.nodes, key=lambda item: item["time"]):
            kind = node["kind"]
            position = node["time"] + offset
            if not self.filters[kind].isChecked() or not 0 <= position < self.ref.duration:
                continue
            if not node.get("manual") and kind not in {"downbeat", "turn"}:
                if kind in {"kick", "transient"} and node["strength"] < threshold:
                    continue
                gap = beat_gap if kind == "beat" else auxiliary_gap
                if position - last.get(kind, -1000) < gap:
                    continue
            last[kind] = position
            result.append({**node, "time": position})
        visible = nodes_by_frame(self.ref, result)
        if self.color_mode.currentData() == "sections":
            return color_by_section(self.ref, visible, self.nodes, offset)
        return sorted(visible.values(), key=lambda node: node["time"])

    def redraw_nodes(self, *_):
        displayed = self.preview_nodes()
        spots = []
        chosen = None
        for node in displayed:
            key = node["kind"]
            selected = node["id"] == self.selected_node
            if selected:
                chosen = node
            spots.append(dict(pos=(node["time"], LANES[key]), data=node["id"],
                              size=12 if selected else 8,
                              symbol="d" if key in {"downbeat", "turn"} else "o",
                              brush=pg.mkBrush(COLORS[node.get("color") or self.colors[key].currentData()]),
                              pen=pg.mkPen("#f2f7fc" if selected else "#171c24", width=1)))
        self.scatter.setData(spots)
        self.drag.setVisible(chosen is not None)
        if chosen:
            self.drag.setBounds((0, max(0, self.ref.duration - 0.001)))
            self.drag.setValue(chosen["time"])
        else:
            self.selected_node = None
        bpm = f"{self.bpm:.1f}" if self.bpm is not None else "—"
        detected = self.detected if self.detected is not None else '—'
        beats_per_bar = self.music_details.get("beats_per_bar")
        unknown = "—" if self.detected is None else "不确定"
        meter = f"每小节 {beats_per_bar} 拍" if beats_per_bar else f"拍号 {unknown}"
        key = (self.music_details.get("key") or unknown).replace(" major", " 大调").replace(" minor", " 小调")
        self.stats.setText(f"BPM {bpm}   ·   {meter}   ·   KEY {key}   ·   拍点 {detected} / 预览 {len(spots)}")
        self.update_controls()

    def node_clicked(self, _, points, event):
        if not points or self.process or self.rpc:
            return
        self.selected_node = points[0].data()
        self.plot.setFocus()
        event.accept()
        self.redraw_nodes()

    def insert_node(self, seconds):
        if not self.ref or self.process or self.rpc or not self.audio_path:
            return
        seconds = max(0, min(seconds, self.ref.duration - 0.001))
        identifier = max((node["id"] for node in self.nodes), default=0) + 1
        self.nodes.append({"id": identifier, "time": seconds - self.offset_seconds(),
                           "kind": "beat", "strength": 1.0, "manual": True})
        self.selected_node = identifier
        self.filters["beat"].setChecked(True)
        self.plot.setFocus()
        self.redraw_nodes()

    def finish_drag(self):
        if self.process or self.rpc:
            return
        for node in self.nodes:
            if node["id"] == self.selected_node:
                node["time"] = self.drag.value() - self.offset_seconds()
                node["manual"] = True
                break
        self.redraw_nodes()

    def delete_selected(self):
        if self.process or self.rpc or self.selected_node is None:
            return
        self.nodes = [node for node in self.nodes if node["id"] != self.selected_node]
        self.selected_node = None
        self.redraw_nodes()

    def plot_click(self, event):
        if not self.audio_path or event.isAccepted():
            return
        box = self.plot.getViewBox()
        if not box.sceneBoundingRect().contains(event.scenePos()):
            return
        seconds = box.mapSceneToView(event.scenePos()).x()
        if event.double() and event.button() == C.Qt.MouseButton.LeftButton:
            self.insert_node(seconds)
            event.accept()
        elif event.button() == C.Qt.MouseButton.LeftButton:
            self.seek(round(seconds * 1000))

    def fit_wave(self):
        if self.ref:
            self.plot.setXRange(0, self.ref.duration, padding=0)

    def sync_wave_scroll(self, *_):
        if not self.ref or not self.audio_path:
            self.wave_scroll.hide()
            return
        duration = self.ref.duration
        first, last = self.plot.getViewBox().viewRange()[0]
        available = max(0.0, duration - (last - first))
        if available <= duration * 1e-4:
            self.wave_scroll.hide()
            return
        scroll = self.wave_scroll
        maximum = max(1, round(WAVE_SCROLL_STEPS * available / duration))
        with C.QSignalBlocker(scroll):
            scroll.setRange(0, maximum)
            scroll.setPageStep(max(1, WAVE_SCROLL_STEPS - maximum))
            scroll.setSingleStep(max(1, scroll.pageStep() // 10))
            scroll.setValue(round(maximum * first / available))
        scroll.show()

    def scroll_wave(self, value):
        if not self.ref or not self.wave_scroll.maximum():
            return
        first, last = self.plot.getViewBox().viewRange()[0]
        width = last - first
        start = max(0.0, self.ref.duration - width) * value / self.wave_scroll.maximum()
        self.plot.setXRange(start, start + width, padding=0)

    def zoom(self, factor):
        if self.ref:
            box = self.plot.getViewBox()
            first, last = box.viewRange()[0]
            middle = (first + last) / 2
            width = min(self.ref.duration, max(0.06, (last - first) * factor))
            first = max(0, min(middle - width / 2, self.ref.duration - width))
            self.plot.setXRange(first, first + width, padding=0)

    def seek(self, position):
        if self.player.duration() > 0:
            self.player.setPosition(max(0, min(position, self.player.duration())))

    def play_audio(self):
        if self.player.position() >= self.player.duration():
            self.player.setPosition(0)
        self.player.play()

    def change_position(self, position):
        blocker = C.QSignalBlocker(self.scrub)
        if not self.scrub.isSliderDown():
            self.scrub.setValue(position)
        del blocker
        self.playhead.setValue(position / 1000)
        self.position.setText(f"{clock(position / 1000)} / {clock(self.player.duration() / 1000)}")
        state = self.player.playbackState()
        self.stop.setEnabled(state == QMediaPlayer.PlaybackState.PlayingState or position > 0)

    def change_duration(self, duration):
        self.scrub.setRange(0, duration)
        self.change_position(self.player.position())
        self.update_controls()

    def playback_error(self, _, description):
        if self.audio_path and description:
            self.message(f"试听未完成 · {description}")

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
        self.player.stop()
        self.settings.setValue("mode", self.mode.currentData())
        self.settings.setValue("colorMode", self.color_mode.currentData())
        self.settings.setValue("sensitivity", self.sensitivity.currentData())
        self.settings.setValue("density", self.density.currentData())
        self.settings.setValue("offsetFrames", self.offset.currentData())
        self.settings.setValue("volume", self.volume.value())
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
