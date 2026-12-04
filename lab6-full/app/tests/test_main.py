import sys
import os

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..')))

def test_basic_math():
    assert 1 + 1 == 2

def test_app_import():
    import main
    assert main is not None
