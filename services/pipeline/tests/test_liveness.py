from tag_pipeline.liveness import Liveness


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def test_starts_fresh() -> None:
    assert Liveness(60, FakeClock()).is_fresh()


def test_goes_stale_past_max_age_and_fresh_again_on_beat() -> None:
    clock = FakeClock()
    liveness = Liveness(60, clock)

    clock.now += 61
    assert not liveness.is_fresh()
    assert liveness.age_seconds() == 61

    liveness.beat()
    assert liveness.is_fresh()
    assert liveness.age_seconds() == 0
