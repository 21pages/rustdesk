import sys
from pathlib import Path


samples = []
for line in Path(sys.argv[1]).read_text().splitlines():
    if line.startswith("RD boot="):
        samples.append({})
    if line.startswith(("RD boot=", "RD readsOK=", "RD endingOK=")):
        samples[-1].update(field.split("=") for field in line.split()[1:])

if [int(row["boot"]) for row in samples] != list(range(int(sys.argv[2]) + 1)):
    sys.exit("Missing, repeated or out-of-order boot samples")

for key in ("starts", "whileEnding", "readsOK", "primed", "blocked", "readFailures",
            "empty", "endingOK", "endingFailures", "error19", "pkFallback", "mismatch",
            "regenerated", "unreadable", "responses"):
    print(f"{key}: install={samples[0][key]} reboots={sum(int(row[key]) for row in samples[1:])}")

errors = []
for row in samples:
    if row["id"] != "same" or row["confirmed"] != "True":
        errors.append(f"boot {row['boot']} ID={row['id']} confirmed={row['confirmed']}")
    for key in ("starts", "primed"):
        if int(row[key]) == 0:
            errors.append(f"boot {row['boot']} missing {key}")
    for key in ("pkFallback", "regenerated", "unreadable", "mismatch"):
        # A fresh VM can have an ID conflict before the first successful registration.
        if key == "mismatch" and row["boot"] == "0":
            continue
        if int(row[key]):
            errors.append(f"boot {row['boot']} {key}={row[key]}")
if not any(int(row["responses"]) for row in samples[1:]):
    errors.append("No HBBS responses after reboot")
if errors:
    sys.exit("\n".join(errors))
print(f"Original ID and confirmed key preserved after {len(samples) - 1} reboots")
