import json, os

path = os.path.join(os.path.dirname(__file__), "results")
os.makedirs(path, exist_ok=True)
file = os.path.join(path, "session_state.json")

data = {
    "current_run_id": "test123",
    "kicked_users": {"badguy": True},
    "placement_counts": {"alice": {"1st": 1}},
    "lurker_usernames": ["alice", "bob"]
}
with open(file, "w", encoding="utf-8") as f:
    json.dump(data, f)

with open(file, "r", encoding="utf-8") as f:
    parsed = json.load(f)

print("WROTE:", file)
print(json.dumps(parsed))
