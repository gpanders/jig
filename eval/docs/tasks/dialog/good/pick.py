import json, subprocess, sys

model, prompt, label = sys.argv[1:]
core = subprocess.Popen(["jig", "serve", "--stdio", "--model", model], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def send(id, method, params):
    core.stdin.write(json.dumps({"id": id, "method": method, "params": params}) + "\n")
    core.stdin.flush()


def answer(dialog):
    chosen = []
    for question in dialog["questions"]:
        labels = [option["label"] for option in question["options"]]
        if label not in labels:
            return {"cancel": {}}
        chosen.append([{"index": labels.index(label)}])
    return {"chosen": chosen}


send(1, "attach", {"version": 1, "name": "pick"})
started, canceled, code, seen = False, False, 1, set()
for line in core.stdout:
    message = json.loads(line)
    if message.get("id") == 1:
        root = message["result"]["snapshot"]["session"]["id"]
        send(2, "subscribe", {"agent": root})
        send(3, "prompt_send", {"agent": root, "text": prompt})
    elif "error" in message:
        break
    elif message.get("method") == "dialog_opened" and message["params"]["id"] not in seen:
        seen.add(message["params"]["id"])
        reply = answer(message["params"])
        canceled = canceled or "cancel" in reply
        send(4, "dialog_reply", {"id": message["params"]["id"], "answer": reply})
    elif message.get("method") == "agent_updated":
        state = message["params"]["state"]
        if state["started_ms"] is not None:
            started = True
        elif started:
            code = 0 if state["ended"]["reason"] == "completed" and not canceled else 1
            break
core.stdin.close()
core.wait()
sys.exit(code)
