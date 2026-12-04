import math

from tenis.analysis import (COURT_CORNERS_M, Ball, analyze, apply_h, classify_side,
                            drop_static, homography)

FPS, W, H = 30.0, 1920.0, 1080.0
NEAR = (900.0, 600.0, 1100.0, 1000.0, 0.9)  # near player box
FAR = (930.0, 250.0, 990.0, 330.0, 0.8)     # far player box
PERIOD = 3.0  # s between two near hits


def rally(seconds: float = 30, bounce: bool = True):
    """Ball shuttles between the near player's racket (y=750) and the far
    player (y=300). Optionally a small bounce bump just before each near hit."""
    balls, persons = [], []
    n = int(PERIOD * FPS)
    for i in range(int(seconds * FPS)):
        ph = (i % n) / n  # 0 = near hit
        d = ph * 2 if ph < 0.5 else 2 - ph * 2  # 0 near .. 1 far
        y = 750 - 450 * d
        if bounce and 0.85 < ph < 0.92:  # ball pops up after bouncing, still incoming
            y -= 25 * math.sin((ph - 0.85) / 0.07 * math.pi)
        x = 1150 - 150 * d
        balls.append([Ball(x, y, 20 - 12 * d, 0.6), Ball(300, 900, 14, 0.7)])  # + ball lying on court
        persons.append([NEAR, FAR])
    return balls, persons


def corners():
    # Simple trapezoid view of the court.
    return [(400.0, 1050.0), (1520.0, 1050.0), (1150.0, 280.0), (770.0, 280.0)]


def test_near_hits_once_per_rally_exchange():
    balls, persons = rally()
    r = analyze(balls, persons, {}, FPS, W, H)
    # 30 s / 3 s = 10 exchanges; the very first may be cut at the clip edge.
    assert 9 <= r["stats"]["hits"] <= 10
    assert len(r["far_hits"]) >= 9
    for h in r["hits"]:
        assert abs((h["t"] % PERIOD)) < 0.2 or abs(h["t"] % PERIOD - PERIOD) < 0.2


def test_bounce_does_not_hide_hit():
    a = analyze(*rally(bounce=False), {}, FPS, W, H)["stats"]["hits"]
    b = analyze(*rally(bounce=True), {}, FPS, W, H)["stats"]["hits"]
    assert a == b


def test_speed_needs_calibration_and_is_sane():
    balls, persons = rally()
    assert analyze(balls, persons, {}, FPS, W, H)["stats"]["speed_avg"] is None
    s = analyze(balls, persons, {}, FPS, W, H, corners=corners())["stats"]
    assert s["speed_samples"] > 0
    assert 15 <= s["speed_avg"] <= 200


def test_rallies():
    s = analyze(*rally(), {}, FPS, W, H)["stats"]
    assert s["rallies"] == 1
    assert s["longest_rally"] >= 18


def test_static_ball_dropped():
    balls, _ = rally(seconds=3)
    clean = drop_static(balls, cell=20, min_run=30)
    assert all(b.x != 300 for f in clean for b in f)


def test_homography_maps_corners():
    h = homography(corners(), COURT_CORNERS_M)
    for (px, py), (mx, my) in zip(corners(), COURT_CORNERS_M):
        u, v = apply_h(h, px, py)
        assert abs(u - mx) < 1e-6 and abs(v - my) < 1e-6


def test_classify_side():
    assert classify_side(400, 250, 200, True) == "forehand"
    assert classify_side(100, 250, 200, True) == "backhand"
    assert classify_side(100, 250, 200, False) == "forehand"
    assert classify_side(270, 250, 200, True) is None  # too close to call
