"""DaFenQi Qt palette and reusable widget styles."""

QT_STYLE = """
QWidget {background:#1b1e24;color:#e6e9ef;font-size:13px;}
QWidget#header {background:#232731;border-bottom:1px solid #363c47;}
QLabel#title {font-size:23px;font-weight:700;}
QLabel#context, QLabel#muted {color:#abb4c5;}
QLabel#status {background:#242c39;border:1px solid #3b4659;border-radius:6px;padding:8px;}
QLabel#stat {color:#a5d4ef;font-size:14px;font-weight:600;}
QLabel#catalogTag {background:#30384a;border:1px solid #44526a;border-radius:8px;padding:3px 8px;color:#e7edf7;}
QFrame#sidebar {background:#232731;border:1px solid #363c47;border-radius:7px;}
QFrame#sidebar QLabel, QFrame#sidebar QCheckBox {background:transparent;}
QFrame#sidebar QCheckBox {spacing:8px;}
QFrame#sidebar QCheckBox::indicator {width:15px;height:15px;border:1px solid #8394ad;border-radius:3px;background:#1b2029;}
QFrame#sidebar QCheckBox::indicator:hover {border-color:#afcae5;}
QFrame#sidebar QCheckBox::indicator:checked {border-color:#78bbe9;background:#347fae;image:url("@CHECKMARK@");}
QPushButton, QComboBox, QSpinBox {background:#303746;border:1px solid #475064;border-radius:5px;padding:5px 8px;min-height:19px;}
QPushButton:hover, QComboBox:hover {border-color:#78a4c9;}
QPushButton:pressed {background:#242f3e;}
QPushButton#primary {background:#2875a7;border-color:#4e98c4;color:white;font-weight:600;}
QPushButton#primary:hover {background:#3286bd;}
QPushButton#identifyTimeline {background:#644e91;border-color:#9077bf;color:white;font-weight:600;}
QPushButton#identifyTimeline:hover {background:#745ca3;}
QPushButton#updateMarkers {background:#28694b;border-color:#53936f;color:white;font-weight:600;}
QPushButton#updateMarkers:hover {background:#327b58;}
QPushButton#primary, QPushButton#updateMarkers {font-size:14px;min-width:88px;min-height:26px;}
QPushButton:disabled, QPushButton#primary:disabled, QPushButton#identifyTimeline:disabled,
QPushButton#updateMarkers:disabled, QComboBox:disabled, QSpinBox:disabled {
    color:#747e8e;background:#262b35;border-color:#353c4a;
}
QComboBox QAbstractItemView {background:#292f3a;selection-background-color:#3b6281;color:#edf1f7;}
QSlider::groove:horizontal {height:4px;background:#393f4d;border-radius:2px;}
QSlider::sub-page:horizontal {background:#649abd;border-radius:2px;}
QSlider::handle:horizontal {width:13px;margin:-5px 0;border-radius:6px;background:#add5eb;}
QToolTip {color:#f1f5fa;background:#303849;border:1px solid #5c6e87;}
QScrollBar#waveScroll:horizontal {height:12px;background:#242c39;border-radius:4px;}
QScrollBar#waveScroll::handle:horizontal {background:#667b95;min-width:24px;border-radius:4px;}
QScrollBar#waveScroll::handle:horizontal:hover {background:#829cba;}
QScrollBar#waveScroll::add-line:horizontal, QScrollBar#waveScroll::sub-line:horizontal {width:0;}
QScrollBar#waveScroll::add-page:horizontal, QScrollBar#waveScroll::sub-page:horizontal {background:transparent;}
"""
