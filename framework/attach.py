"""Allure attachments that silently no-op when allure-pytest is not installed (e.g. offline unit tests)."""
from pathlib import Path

try:
    import allure
except ImportError:  # pragma: no cover
    allure = None


def text(name: str, body: str) -> None:
    if allure and body:
        allure.attach(body, name=name, attachment_type=allure.attachment_type.TEXT)


def file(name: str, path: Path) -> None:
    if allure and Path(path).is_file():
        allure.attach.file(str(path), name=name, attachment_type=allure.attachment_type.TEXT)
