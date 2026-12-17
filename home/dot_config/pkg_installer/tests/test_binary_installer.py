from __future__ import annotations

import dataclasses
import io
import logging
from base64 import b64encode
from pathlib import Path
from types import SimpleNamespace

import pytest
import requests

import executable_binary_installer as installer
import state


class FakeSession:
    """Answers release lookups from a {url fragment: (status, tag)} map."""

    def __init__(self, answers: dict[str, tuple[int, str]], headers: dict[str, str] | None = None) -> None:
        self.answers = answers
        self.headers = headers or {}
        self.urls: list[str] = []
        self.request_headers: list[dict[str, str]] = []

    def __enter__(self) -> FakeSession:
        return self

    def __exit__(self, *_exc: object) -> None:
        return None

    def get_redirect_target(self, _response: object) -> None:
        return None

    def get(self, url: str, **kwargs: object) -> SimpleNamespace:
        self.urls.append(url)
        self.request_headers.append(dict(kwargs.get("headers") or {}))
        status, tag = next(v for k, v in self.answers.items() if k in url)
        body = {"tag_name": tag}
        return SimpleNamespace(
            status_code=status,
            headers=self.headers,
            close=lambda: None,
            json=lambda: [body] if "/api/v4/" in url else body,
        )


@pytest.fixture
def env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> SimpleNamespace:
    ctx = installer.InstallerContext(
        install_dir=tmp_path / "bin",
        man_dir=tmp_path / "man",
        temp_dir=tmp_path / "tmp",
        github_auth_header={},
        gitlab_token=None,
    )
    for d in (ctx.install_dir, ctx.temp_dir):
        d.mkdir()
    downloads: list[str] = []
    download_headers: list[dict[str, str]] = []

    def fake_download(
        _session: object,
        _url: str,
        asset: str,
        *,
        destination_dir: Path,
        headers: dict[str, str] | None = None,
        **_kw: object,
    ) -> Path:
        downloads.append(asset)
        download_headers.append(dict(headers or {}))
        path = destination_dir / asset
        path.write_text("bin")
        return path

    monkeypatch.setattr(installer, "_download_asset", fake_download)
    monkeypatch.delenv("FLAG_INSTALL_IS_ESSENTIAL_ONLY", raising=False)
    monkeypatch.delenv("FLAG_INSTALL_NOT_EXISTS_ONLY", raising=False)
    monkeypatch.setenv("INSTALL_LOCATION", "")
    return SimpleNamespace(
        ctx=ctx, downloads=downloads, download_headers=download_headers, monkeypatch=monkeypatch
    )


def tool(name: str, provider: str = "github") -> dict:
    return {"name": name, "method": "binary", provider: {"repo": f"o/{name}", "release_asset": name}}


def run(
    env: SimpleNamespace, session: FakeSession, tools: list[dict], recorded: dict, installed: list
) -> list[str]:
    env.monkeypatch.setattr(
        installer,
        "requests",
        SimpleNamespace(Session=lambda: session, RequestException=requests.RequestException),
    )
    return installer.binaries_installer(
        tools,
        ctx=env.ctx,
        on_installed=lambda t, v=None: installed.append((t["name"], v)),
        install_state=recorded,
    )


def test_unchanged_entry_and_same_tag_skips_download(env: SimpleNamespace) -> None:
    fd = tool("fd")
    recorded = {"fd": {"entry": state.entry_hash(fd), "version": "v2"}}
    installed: list = []

    run(env, FakeSession({"o/fd": (200, "v2")}), [fd], recorded, installed)

    assert env.downloads == []
    assert installed == []


def test_new_tag_installs_and_records_it(env: SimpleNamespace) -> None:
    fd = tool("fd")
    recorded = {"fd": {"entry": state.entry_hash(fd), "version": "v1"}}
    installed: list = []

    run(env, FakeSession({"o/fd": (200, "v2")}), [fd], recorded, installed)

    assert env.downloads == ["fd"]
    assert installed == [("fd", "v2")]


def test_lookup_failure_keeps_tool_and_continues(env: SimpleNamespace) -> None:
    fd, bat = tool("fd"), tool("bat")
    installed: list = []

    run(env, FakeSession({"o/fd": (500, ""), "o/bat": (200, "v3")}), [fd, bat], {}, installed)

    assert installed == [("bat", "v3")]


def test_rate_limit_stops_provider_queries(env: SimpleNamespace) -> None:
    fd, bat, gl = tool("fd"), tool("bat"), tool("gl", "gitlab")
    session = FakeSession(
        {"o/fd": (403, ""), "o/bat": (200, "v1"), "o%2Fgl": (200, "v9")}, {"X-RateLimit-Remaining": "0"}
    )
    installed: list = []

    run(env, session, [fd, bat, gl], {}, installed)

    assert not any("o/bat" in url for url in session.urls)
    assert installed == [("gl", "v9")]


def test_github_auth_header_cases() -> None:
    dummy = "dummy-token"  # not a real token
    basic = installer._make_github_auth_header("user", dummy)["Authorization"]

    assert basic == "Basic " + b64encode(f"user:{dummy}".encode()).decode()
    assert installer._make_github_auth_header(None, dummy) == {"Authorization": f"Bearer {dummy}"}
    assert installer._make_github_auth_header("user", None) == {}
    assert installer._make_github_auth_header(None, None) == {}


def test_429_is_a_rate_limit(env: SimpleNamespace) -> None:
    fd, bat = tool("fd"), tool("bat")
    session = FakeSession({"o/fd": (429, ""), "o/bat": (200, "v1")})
    installed: list = []

    run(env, session, [fd, bat], {}, installed)

    assert not any("o/bat" in url for url in session.urls)
    assert installed == []


def test_gitlab_rate_limit_leaves_github_working(env: SimpleNamespace) -> None:
    gl1, gl2, fd = tool("gl1", "gitlab"), tool("gl2", "gitlab"), tool("fd")
    session = FakeSession({"o%2Fgl1": (429, ""), "o%2Fgl2": (200, "v1"), "o/fd": (200, "v2")})
    installed: list = []

    run(env, session, [gl1, gl2, fd], {}, installed)

    assert not any("o%2Fgl2" in url for url in session.urls)
    assert installed == [("fd", "v2")]


def test_rate_limit_warns_once_and_names_token(
    env: SimpleNamespace, caplog: pytest.LogCaptureFixture
) -> None:
    tools = [tool("fd"), tool("bat"), tool("rg")]

    with caplog.at_level(logging.INFO):
        run(env, FakeSession({"o/fd": (403, "")}, {"X-RateLimit-Remaining": "0"}), tools, {}, [])

    warnings = [r.getMessage() for r in caplog.records if r.levelno == logging.WARNING]
    assert len(warnings) == 1
    assert "GITHUB_TOKEN" in warnings[0]
    infos = [r.getMessage() for r in caplog.records if r.levelno == logging.INFO]
    assert "bat: skipped, github is rate-limited" in infos


def test_broken_tool_entry_is_not_a_failed_lookup(env: SimpleNamespace) -> None:
    broken = {"name": "fd", "method": "binary", "github": {"release_asset": "fd"}}  # no repo

    with pytest.raises(KeyError):
        run(env, FakeSession({}), [broken], {}, [])


def test_changed_entry_reinstalls_at_same_tag(env: SimpleNamespace) -> None:
    fd = tool("fd")
    recorded = {"fd": {"entry": "stale", "version": "v2"}}
    installed: list = []

    run(env, FakeSession({"o/fd": (200, "v2")}), [fd], recorded, installed)

    assert env.downloads == ["fd"]
    assert installed == [("fd", "v2")]


def test_403_with_retry_after_stops_the_provider(env: SimpleNamespace) -> None:
    fd, bat = tool("fd"), tool("bat")
    session = FakeSession({"o/fd": (403, ""), "o/bat": (200, "v1")}, {"Retry-After": "60"})

    run(env, session, [fd, bat], {}, [])

    assert not any("o/bat" in url for url in session.urls)


def test_bare_403_warns_for_that_tool_only(env: SimpleNamespace, caplog: pytest.LogCaptureFixture) -> None:
    fd, bat = tool("fd"), tool("bat")
    session = FakeSession({"o/fd": (403, ""), "o/bat": (200, "v1")})
    installed: list = []

    with caplog.at_level(logging.WARNING):
        run(env, session, [fd, bat], {}, installed)

    assert installed == [("bat", "v1")]
    assert [r.getMessage() for r in caplog.records if "fd" in r.getMessage()]
    assert not any("rate limit" in r.getMessage() for r in caplog.records)


def test_install_failure_does_not_stop_next_tool(
    env: SimpleNamespace, caplog: pytest.LogCaptureFixture
) -> None:
    fd, bat = tool("fd"), tool("bat")
    ok_download = installer._download_asset

    def flaky(session: object, url: str, asset: str, **kw: object) -> Path:
        if asset == "fd":
            raise RuntimeError("boom")
        return ok_download(session, url, asset, **kw)

    env.monkeypatch.setattr(installer, "_download_asset", flaky)
    recorded = {"fd": {"entry": "old", "version": "v0"}}
    installed: list = []

    with caplog.at_level(logging.ERROR):
        failed = run(
            env, FakeSession({"o/fd": (200, "v2"), "o/bat": (200, "v3")}), [fd, bat], recorded, installed
        )

    assert installed == [("bat", "v3")]
    assert recorded == {"fd": {"entry": "old", "version": "v0"}}
    assert failed == ["fd"]
    assert any("fd" in r.getMessage() and "boom" in r.getMessage() for r in caplog.records)


@pytest.mark.parametrize(("failed", "code"), [(["fd"], 1), ([], 0)])
def test_cli_exit_code_follows_failures(env: SimpleNamespace, failed: list[str], code: int) -> None:
    env.monkeypatch.setattr(installer, "requests", object())
    env.monkeypatch.setattr(installer, "_build_context", lambda: env.ctx)
    env.monkeypatch.setattr(installer, "load_all_tools", lambda: [tool("fd")])
    env.monkeypatch.setattr(installer, "binaries_installer", lambda *_a, **_k: failed)

    assert installer.main(["binary_installer.py", "-t", "fd"]) == code


def test_cli_update_uses_and_records_install_state(env: SimpleNamespace, tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    fd, bat = tool("fd"), tool("bat")
    state.save(path, {"fd": {"entry": state.entry_hash(fd), "version": "v1"}})
    session = FakeSession({"o/fd/": (200, "v1"), "o/bat/": (200, "v3")})
    env.monkeypatch.setattr(
        installer,
        "requests",
        SimpleNamespace(Session=lambda: session, RequestException=requests.RequestException),
    )
    env.monkeypatch.setattr(installer, "_build_context", lambda: env.ctx)
    env.monkeypatch.setattr(installer, "load_all_tools", lambda: [fd, bat])
    env.monkeypatch.setattr(state, "state_path", lambda: path)

    assert installer.main(["binary_installer.py", "--update"]) == 0

    assert env.downloads == ["bat"]
    assert state.load(path, [fd, bat])["bat"] == {"entry": state.entry_hash(bat), "version": "v3"}


def test_cli_without_update_ignores_install_state(env: SimpleNamespace, tmp_path: Path) -> None:
    path = tmp_path / "state.json"
    fd = tool("fd")
    state.save(path, {"fd": {"entry": state.entry_hash(fd), "version": "v1"}})
    session = FakeSession({"o/fd/": (200, "v1")})
    env.monkeypatch.setattr(
        installer,
        "requests",
        SimpleNamespace(Session=lambda: session, RequestException=requests.RequestException),
    )
    env.monkeypatch.setattr(installer, "_build_context", lambda: env.ctx)
    env.monkeypatch.setattr(installer, "load_all_tools", lambda: [fd])
    env.monkeypatch.setattr(state, "state_path", lambda: path)

    assert installer.main(["binary_installer.py", "-t", "fd"]) == 0

    assert env.downloads == ["fd"]


class _HopAdapter(requests.adapters.BaseAdapter):
    """Serves scripted redirects, then a 200, and records every request it sees."""

    def __init__(self, locations: list[str]) -> None:
        super().__init__()
        self.locations = locations
        self.hops: list[tuple[str, dict[str, str]]] = []

    def send(self, request: requests.PreparedRequest, **_kw: object) -> requests.Response:
        assert request.url is not None
        self.hops.append((request.url, dict(request.headers)))
        response = requests.Response()
        response.request = request
        response.url = request.url
        response.connection = self
        if len(self.hops) <= len(self.locations):
            response.status_code = 302
            response.headers["Location"] = self.locations[len(self.hops) - 1]
            response.raw = io.BytesIO(b"")
        else:
            response.status_code = 200
            response.raw = io.BytesIO(b"bin")
        return response

    def close(self) -> None:
        pass


GITLAB_URL = "https://gitlab.com/o/glab/-/releases/v1/downloads/glab.tar.gz"
GITLAB_TOKEN = {"PRIVATE-TOKEN": "dummy-token"}  # not a real token
GITHUB_URL = "https://github.com/o/fd/releases/download/v1/fd.tar.gz"
GITHUB_TOKEN = {"Authorization": "Bearer dummy"}  # not a real token


@pytest.mark.parametrize(
    ("start", "token", "locations", "kept"),
    [
        pytest.param(GITLAB_URL, GITLAB_TOKEN, ["https://cdn.example.net/x"], [False], id="cross-host"),
        pytest.param(GITLAB_URL, GITLAB_TOKEN, ["/other/x"], [True], id="relative"),
        pytest.param(GITLAB_URL, GITLAB_TOKEN, ["//evil.example/x"], [False], id="protocol-relative"),
        pytest.param(GITLAB_URL, GITLAB_TOKEN, ["http://gitlab.com/x"], [False], id="https-to-http"),
        pytest.param(
            GITLAB_URL,
            GITLAB_TOKEN,
            ["https://cdn.example.net/x", "https://gitlab.com/y"],
            [False, False],
            id="away-and-back",
        ),
        pytest.param(
            GITLAB_URL, GITLAB_TOKEN, ["https://evil.com\\@gitlab.com/x"], [False], id="backslash-userinfo"
        ),
        pytest.param(
            GITLAB_URL, GITLAB_TOKEN, ["https://gitlab.com@evil.com/x"], [False], id="userinfo-host"
        ),
        pytest.param(
            GITHUB_URL,
            GITHUB_TOKEN,
            ["https://objects.githubusercontent.com/x"],
            [False],
            id="github-authorization",
        ),
    ],
)
def test_download_drops_token_after_leaving_origin(
    tmp_path: Path, start: str, token: dict[str, str], locations: list[str], kept: list[bool]
) -> None:
    adapter = _HopAdapter(locations)
    session = requests.Session()
    session.trust_env = False  # ignore ~/.netrc and proxy env so only the scripted headers are seen
    session.mount("https://", adapter)
    session.mount("http://", adapter)

    installer._download_asset(session, start, "asset.bin", headers=dict(token), destination_dir=tmp_path)

    ((name, value),) = token.items()
    assert len(adapter.hops) == len(locations) + 1
    assert adapter.hops[0][1][name] == value
    assert [hop[1].get(name) == value for hop in adapter.hops[1:]] == kept
    assert (tmp_path / "asset.bin").read_bytes() == b"bin"


@pytest.mark.parametrize(
    ("location", "kept"),
    [
        pytest.param("https://other.example/api/x", False, id="cross-host"),
        pytest.param("/redirected/api", True, id="relative"),
    ],
)
def test_gitlab_lookup_drops_token_after_leaving_origin(location: str, kept: bool) -> None:
    adapter = _HopAdapter([location])
    adapter_json = b'[{"tag_name": "v1"}]'
    send = adapter.send

    def send_json(request: requests.PreparedRequest, **kw: object) -> requests.Response:
        response = send(request, **kw)
        if response.status_code == 200:
            response.raw = io.BytesIO(adapter_json)
        return response

    adapter.send = send_json  # type: ignore[method-assign]
    session = requests.Session()
    session.trust_env = False  # ignore ~/.netrc and proxy env so only the scripted headers are seen
    session.mount("https://", adapter)

    gitlab_tool = {"gitlab": {"repo": "o/glab", "host": "https://gitlab.example"}}
    ctx = installer.InstallerContext(
        install_dir=Path("."),
        man_dir=Path("."),
        temp_dir=Path("."),
        github_auth_header={},
        gitlab_token="dummy-token",  # not a real token
        gitlab_host="https://gitlab.example",
    )
    tag = installer._get_latest_release_tag_from_gitlab_api(session, gitlab_tool, ctx)

    assert tag == "v1"
    first, second = adapter.hops
    assert first[1]["PRIVATE-TOKEN"] == "dummy-token"
    assert ("PRIVATE-TOKEN" in second[1]) is kept
    assert first[0].count("per_page=1") == 1
    assert "?" not in second[0]  # params ride on the first hop only


def _gitlab_ctx(
    host: str | None, token: str | None = "dummy-token"
) -> installer.InstallerContext:  # not a real token
    return installer.InstallerContext(
        install_dir=Path(),
        man_dir=Path(),
        temp_dir=Path(),
        github_auth_header={},
        gitlab_token=token,
        gitlab_host=host,
    )


@pytest.mark.parametrize(
    ("gitlab_host", "tool_host", "sent"),
    [
        ("https://gitlab.example.com", "https://gitlab.example.com", True),
        ("https://GitLab.Example.com", "https://gitlab.example.com", True),
        ("https://gitlab.example.com/", "https://gitlab.example.com", True),
        ("https://gitlab.example.com/some/path", "https://gitlab.example.com", True),
        ("gitlab.example.com", "https://gitlab.example.com", True),
        ("https://gitlab.example.com:443", "https://gitlab.example.com", True),
        ("https://gitlab.example.com", "https://gitlab.example.com:443/", True),
        (None, "https://gitlab.com", True),
        ("", "https://gitlab.com", True),
        (None, "https://gitlab.example.com", False),
        ("https://gitlab.example.com", "https://gitlab.com", False),
        ("https://gitlab.example.com", "http://gitlab.example.com", False),
        ("http://gitlab.example.com", "https://gitlab.example.com", False),
        ("https://gitlab.example.com", "https://gitlab.example.com:8443", False),
        ("https://gitlab.com", "https://evil.com\\@gitlab.com", False),
        ("https://gitlab.com", "https://gitlab.com@evil.com", False),
        ("https://gitlab.com", "https://user@gitlab.com", False),
        ("https://gitlab.com", "https://gitlab.com /x", False),
        ("https://gitlab.com", "https://gitlab.com\t.evil.com", False),
    ],
)
def test_gitlab_token_only_for_matching_host(gitlab_host: str | None, tool_host: str, sent: bool) -> None:
    headers = installer._gitlab_headers(_gitlab_ctx(gitlab_host), tool_host)

    assert headers == ({"PRIVATE-TOKEN": "dummy-token"} if sent else {})  # not a real token


def test_gitlab_headers_empty_without_token() -> None:
    assert installer._gitlab_headers(_gitlab_ctx(None, token=None), "https://gitlab.com") == {}


def test_build_context_reads_gitlab_host(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("GITLAB_TOKEN", "dummy-token")  # not a real token
    monkeypatch.setenv("GITLAB_HOST", "https://gitlab.example.com")
    monkeypatch.setenv("GITHUB_TOKEN", "dummy-gh-token")  # not a real token
    monkeypatch.delenv("GITHUB_API_TOKEN", raising=False)
    monkeypatch.setenv("GITHUB_USERNAME", "dummy-user")
    monkeypatch.delenv("GITHUB_API_USERNAME", raising=False)

    ctx = installer._build_context()
    installer.cleanup()

    assert ctx.gitlab_host == "https://gitlab.example.com"


@pytest.mark.parametrize(
    ("gitlab_host", "sent"),
    [("https://gitlab.example.com", False), ("https://gitlab.com", True), (None, True)],
)
def test_gitlab_tool_token_follows_gitlab_host(
    env: SimpleNamespace, gitlab_host: str | None, sent: bool
) -> None:
    env.ctx = dataclasses.replace(
        env.ctx, gitlab_token="dummy-token", gitlab_host=gitlab_host
    )  # not a real token
    gl = tool("gl", "gitlab")
    session = FakeSession({"o%2Fgl": (200, "v1")})

    run(env, session, [gl], {}, [])

    assert session.urls
    assert all(("PRIVATE-TOKEN" in h) is sent for h in session.request_headers)
    assert env.download_headers
    assert all(("PRIVATE-TOKEN" in h) is sent for h in env.download_headers)
