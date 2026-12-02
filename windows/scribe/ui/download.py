"""First-run window: downloading and unpacking the speech model, with a progress bar."""

from __future__ import annotations

from PySide6.QtCore import Qt
from PySide6.QtWidgets import QDialog, QProgressBar, QPushButton, QVBoxLayout

from .theme import stylesheet
from .widgets import hbox, label


class DownloadWindow(QDialog):
    def __init__(self, on_quit):
        super().__init__(None, Qt.WindowType.Window)
        self.setWindowTitle("Scribe: getting ready")
        self.setStyleSheet(stylesheet())
        self.setMinimumWidth(500)
        v = QVBoxLayout(self)
        v.setContentsMargins(24, 20, 24, 20)
        v.setSpacing(10)
        v.addWidget(label("Setting up Scribe", "SheetTitle"))
        v.addWidget(label("Scribe turns speech into text on this PC. It needs a one-time download of the speech model "
                          "(about 480 MB, about 650 MB once unpacked) into your own AppData folder. No admin rights "
                          "needed.", "Secondary", wrap=True))
        self.stage = label("Starting…", "Headline")
        v.addWidget(self.stage)
        self.bar = QProgressBar()
        self.bar.setRange(0, 1000)
        v.addWidget(self.bar)
        self.detail = label("", "Meta")
        v.addWidget(self.detail)
        q = QPushButton("Quit")
        q.clicked.connect(on_quit)
        v.addLayout(hbox("stretch", q))
        self._on_quit = on_quit

    def update_progress(self, stage: str, frac, detail: str):
        self.stage.setText(stage)
        if frac is None:
            self.bar.setRange(0, 0)
        else:
            self.bar.setRange(0, 1000)
            self.bar.setValue(int(frac * 1000))
        self.detail.setText(detail)

    def closeEvent(self, e):
        self._on_quit()
        e.accept()
