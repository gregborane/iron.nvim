"""Matplotlib's Agg renderer with inline output to an Iron terminal REPL."""

from matplotlib.backend_bases import FigureManagerBase
from matplotlib.backends.backend_agg import FigureCanvasAgg
from matplotlib._pylab_helpers import Gcf

from iron_image import display_matplotlib


class FigureManager(FigureManagerBase):
    def show(self):
        display_matplotlib(self.canvas)


class FigureCanvas(FigureCanvasAgg):
    manager_class = FigureManager


def show(*, block=None):
    for manager in Gcf.get_all_fig_managers():
        manager.show()
