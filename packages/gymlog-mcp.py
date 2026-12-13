"""Read GymLog history and plans, and atomically update preferences."""

import json
import math
import os
import sys
import tempfile
from pathlib import Path

from mcp.server.fastmcp import FastMCP

state = Path(sys.argv[1])
preferences = Path(sys.argv[2]) / "config.json"
days = {"mon", "tue", "wed", "thu", "fri", "sat", "sun"}
mcp = FastMCP("GymLog")


def load(name):
    try:
        return json.loads((state / name).read_text())
    except FileNotFoundError:
        return {}


@mcp.tool()
def get_preferences() -> dict:
    """Read GymLog's saved preferences. An empty object means the app uses built-in defaults."""
    try:
        return json.loads(preferences.read_text())
    except FileNotFoundError:
        return {}


@mcp.tool()
def set_preferences(rest_seconds: int, workout_by_day: dict[str, str], weigh_in_days: list[str]) -> dict:
    """Set rest and schedule while preserving exercise targets. Use mon..sun, mapping workout days to plan keys and listing days that should open Body weight until logged."""
    if not 10 <= rest_seconds <= 900:
        raise ValueError("rest_seconds must be 10–900")
    if (set(workout_by_day) | set(weigh_in_days)) - days:
        raise ValueError("Use weekday keys mon, tue, wed, thu, fri, sat, sun")
    if set(workout_by_day.values()) - (set(training_plans()) | {"A", "B", "C"}):
        raise ValueError("Use the plan keys from training_plans")
    return save_preferences(get_preferences() | {
        "restSeconds": rest_seconds,
        "workoutByDay": workout_by_day,
        "weighInDays": list(dict.fromkeys(weigh_in_days)),
    })


@mcp.tool()
def set_exercise_target(exercise_key: str, target_kg: float | None = None, min_reps: int | None = None, max_reps: int | None = None) -> dict:
    """Set the suggested weight for upcoming workouts using this exercise key. Null target_kg restores the last logged weight. Omit both rep bounds to preserve the existing range (or use the plan range if none was overridden)."""
    if not exercise_key.strip() or exercise_key != exercise_key.strip():
        raise ValueError("Use a nonempty exercise key without surrounding spaces")
    if target_kg is not None and (not math.isfinite(target_kg) or target_kg < 0):
        raise ValueError("target_kg must be finite and nonnegative")
    if (min_reps is None) != (max_reps is None) or (min_reps is not None and not 1 <= min_reps <= max_reps):
        raise ValueError("Provide both rep bounds or neither; require 1 <= min_reps <= max_reps")
    config = get_preferences()
    target = config.setdefault("exerciseTargets", {}).setdefault(exercise_key, {})
    target["targetKg"] = target_kg
    if min_reps is not None:
        target.update(minReps=min_reps, maxReps=max_reps)
    return save_preferences(config)


def save_preferences(config):
    fd, temp = tempfile.mkstemp(dir=preferences.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(config, stream, indent=2)
            stream.write("\n")
            os.fchmod(stream.fileno(), 0o640)
        os.replace(temp, preferences)
    finally:
        Path(temp).unlink(missing_ok=True)
    return config


def recent(rows, limit):
    if not 1 <= limit <= 30:
        raise ValueError("limit must be between 1 and 30")
    return sorted(rows, key=lambda row: (row.get("date", ""), row.get("updated", "")), reverse=True)[:limit]


@mcp.tool()
def training_plans() -> dict:
    """Read the configured GymLog training plans. An empty object means no plan file exists."""
    try:
        return json.loads(preferences.with_name("plans.json").read_text())
    except FileNotFoundError:
        return {}


@mcp.tool()
def recent_workouts(limit: int = 5, exercise: str = "") -> list[dict]:
    """Read recent finished workouts. Optionally filter by exercise name or key (substring). Includes recorded reps; don't volunteer previous rep counts during a workout."""
    needle = exercise.casefold()
    results = []
    for session in load("logs.json").get("sessions", {}).values():
        if not session.get("finishedAt"):
            continue
        exercises = []
        for item in session.get("exercises", []):
            name, key = item.get("name", ""), item.get("key", "")
            if needle not in name.casefold() and needle not in key.casefold():
                continue
            sets = [
                {"kg": entry.get("kg"), "seconds": entry["seconds"]}
                if entry.get("seconds") is not None else {"kg": entry.get("kg"), "reps": entry.get("reps")}
                for entry in item.get("log", []) if entry.get("done")
            ]
            unit = item.get("unit", "kg")
            for result, entry in zip(sets, (s for s in item.get("log", []) if s.get("done"))):
                if entry.get("warmup"):
                    result["warmup"] = True
                if "restedSeconds" in entry:
                    result["restedSeconds"] = entry["restedSeconds"]
                if entry.get("ts"):
                    result["completedAt"] = entry["ts"]
                if unit != "kg":
                    result.pop("kg")
                    if unit is not None:
                        result.update(unit=unit, value=entry.get("value"))
            if sets:
                exercises.append({"exercise": name or key, "exerciseKey": key, "finishedAt": item.get("finishedAt"), "sets": sets})
        if exercises:
            results.append({"date": session.get("date"), "plan": session.get("plan"), "updated": session.get("finishedAt"), "exercises": exercises})
    return recent(results, limit)


@mcp.tool()
def recent_weigh_ins(limit: int = 14) -> list[dict]:
    """Read recent body-weight observations in kg, excluding deleted entries."""
    rows = (row for row in load("logs.json").get("weights", {}).values() if not row.get("deleted"))
    return [{"date": row["date"], "kg": row["kg"]} for row in recent(rows, limit)]


if __name__ == "__main__":
    mcp.run()
