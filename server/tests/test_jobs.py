import pytest

from tenis.jobs import validate_url


def test_validate_url():
    assert validate_url("https://kick.com/canal/videos/abc")[0] == "kick"
    assert validate_url("https://www.youtube.com/watch?v=x")[0] == "youtube"
    assert validate_url("https://youtu.be/x")[0] == "youtube"
    for bad in ("http://kick.com/x", "https://evilkick.com/x", "https://youtube.com.evil.io/x", "file:///etc"):
        with pytest.raises(ValueError):
            validate_url(bad)
