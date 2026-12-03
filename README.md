*This project has been created as part of the 42 curriculum by radakrou.*

# Codexion

## Description

Codexion is a concurrency simulation written in C with POSIX threads.

A group of coders sit around a circular table. Between each pair of coders lies one USB dongle, so there are as many dongles as coders. To compile, a coder needs **both** dongles next to them (left and right) at the same time. Each coder repeats the same cycle:

**compile → debug → refactor → compile → ...**

A coder **burns out** if they do not start compiling within `time_to_burnout` milliseconds of the start of their last compile (or of the simulation). The simulation ends when a coder burns out, or when every coder has compiled at least `number_of_compiles_required` times.

The goal of the project is to share a limited resource (the dongles) between many threads **without deadlocks, without starvation and without data races**, while respecting:

- a **cooldown**: a released dongle cannot be taken again before `dongle_cooldown` ms;
- a **fair arbitration policy**: `fifo` (first request served first) or `edf` (Earliest Deadline First: the coder closest to burning out is served first);
- **precise logging**: a burnout must be reported within 10 ms, and log lines must never mix.

Each coder is a thread, a separate monitor thread detects burnouts, and the waiting line for dongles is a priority queue (binary heap) implemented from scratch.

## Instructions

### Compilation

```bash
make        # builds the codexion executable
make clean  # removes object files
make fclean # removes object files and the executable
make re     # rebuilds everything
```

The project compiles with `cc -Wall -Wextra -Werror -pthread`.

### Execution

```bash
./codexion number_of_coders time_to_burnout time_to_compile time_to_debug \
           time_to_refactor number_of_compiles_required dongle_cooldown scheduler
```

All arguments are mandatory. Times are in milliseconds. `scheduler` must be exactly `fifo` or `edf`. Negative numbers, non-numeric values, `0` coders, overflowing values, a wrong number of arguments or an unknown scheduler are rejected with an error message.

### Examples

```bash
./codexion 5 800 200 200 200 3 0 edf    # nobody should burn out
./codexion 5 800 200 200 200 3 50 fifo  # same, with a 50 ms dongle cooldown
./codexion 4 310 200 100 100 3 0 edf    # impossible timing: a coder burns out
./codexion 1 800 200 200 200 2 0 fifo   # one coder, one dongle: burns out at 800
```

### Output format

```
timestamp_in_ms X has taken a dongle
timestamp_in_ms X is compiling
timestamp_in_ms X is debugging
timestamp_in_ms X is refactoring
timestamp_in_ms X burned out
```

## Blocking cases handled

### Deadlock prevention (Coffman's conditions)

A deadlock needs all four Coffman conditions at the same time. Codexion breaks two of them:

- **Mutual exclusion**: kept on purpose, a dongle can only be used by one coder at a time.
- **Hold and wait**: **broken**. A coder never holds one dongle while waiting for the other. Both dongles are checked and taken together, in one step, while holding the scheduler mutex (`are_dongles_available` then `grant_dongles`). If either one is busy or cooling down, the coder takes nothing and waits.
- **No preemption**: kept, a dongle is only released by the coder holding it, after compiling.
- **Circular wait**: **broken** as a consequence, since nobody holds a dongle while waiting, no circular chain of "I hold one and wait for yours" can form.

### Starvation prevention

Every coder who wants to compile submits a request into a priority queue (binary heap). The priority comes from the scheduler:

- **fifo**: each request gets an increasing ticket number (`order`); the lowest ticket goes first.
- **edf**: the request with the earliest deadline (`last_compile_start + time_to_burnout`) goes first. Equal deadlines are broken by the ticket number, so the order is always deterministic.

A coder may take their dongles only if **no request with a higher priority is waiting for one of the same dongles** (`is_my_turn`). This keeps the policy fair: nobody can jump ahead of a more urgent neighbor. To avoid one blocked coder freezing the whole table, a higher-priority neighbor only blocks you if they could actually go right now (none of their dongles is in use). Non-neighboring coders can therefore compile in parallel. Under `edf`, the most urgent coder is always allowed to go as soon as their dongles are ready, which guarantees liveness when the parameters are feasible.

### Cooldown handling

When dongles are released, each one stores `available_at = now + dongle_cooldown`. A dongle is available only if it is not in use **and** its cooldown has passed. When it is a coder's turn and the only problem is the cooldown, the coder sleeps with `pthread_cond_timedwait` until the exact time the later of the two dongles becomes ready (`get_ready_time`, `wait_for_cooldown`), instead of busy-waiting.

### Precise burnout detection

A separate monitor thread checks every coder about every millisecond (`usleep(1000)`). If `now - last_compile_start >= time_to_burnout` for a coder who has not finished, it sets `stop = 1`, wakes every waiting thread and prints the burnout using the detection time. Burnouts are reported within about 1 ms, well within the 10 ms limit. A coder's `last_compile_start` is updated under the same mutex the monitor uses, so the monitor never reads a half-written value.

### Single coder

With one coder there is only one dongle, so compiling is impossible. The coder takes the single dongle, logs it, and waits until the monitor reports the burnout.

### Log serialization

Every log line goes through `print_status`, which locks `log_mutex`, checks that the simulation has not stopped, prints the full line, then unlocks. Two messages can never interleave, and no state change is printed after a burnout.

### Clean shutdown

When the simulation ends (burnout or all compiles done), `stop` is set under the scheduler mutex and the condition variable is broadcast, so every sleeping coder wakes up, sees `stop` and exits. All threads are joined, then every mutex, the condition variable and all allocated memory are freed.

## Thread synchronization mechanisms

| Primitive | What it protects / does |
|---|---|
| `scheduler.mutex` (`pthread_mutex_t`) | The request heap, the ticket counter `next_order`, each dongle's `in_use` and `available_at`, each coder's `last_compile_start` and `state`, and the `stop` flag. |
| `scheduler.condition` (`pthread_cond_t`) | Lets coders sleep while waiting for their turn or for a cooldown, instead of spinning. |
| `dongles[i].mutex` (`pthread_mutex_t`, one per dongle) | Represents physically holding the dongle: locked in `grant_dongles`, held during the whole compile, unlocked in `release_dongles`. |
| `log_mutex` (`pthread_mutex_t`) | Serializes all output so lines never mix. |

### How coders and the monitor communicate

- **Requesting dongles**: `submit_request` locks the scheduler mutex, takes a ticket and inserts the request into the heap as one atomic step.
- **Waiting**: `wait_for_turn` loops while holding the scheduler mutex. If the coder cannot go, it sleeps with `pthread_cond_wait` (when it depends on other coders) or `pthread_cond_timedwait` (when only the cooldown is left). Both release the mutex while sleeping and take it back on wake-up, so other threads can work in the meantime.
- **Waking**: `pthread_cond_broadcast` is called whenever something a sleeper may be waiting on changes: dongles released, a coder finished, a new request, or the simulation stopping. Broadcast (not signal) is used because each coder waits for different dongles, so every sleeper must re-check its own situation.
- **Stopping**: the monitor (on burnout) or the main thread (when all coders are done) sets `stop = 1` and broadcasts while holding the scheduler mutex. Coders read `stop` through `sim_stopped`, which takes the same mutex.

### Examples of race conditions prevented

- **Duplicate tickets**: without the mutex in `submit_request`, two coders could read `next_order` at the same moment and get the same ticket, breaking FIFO order. The mutex makes "take a ticket and join the line" one indivisible step.
- **Two coders taking the same dongle**: the "are both dongles free?" check and the "mark them in use" update happen under the same lock, so no other coder can sneak in between them.
- **Lost wake-up**: `stop` is set and the broadcast is sent while holding the scheduler mutex. A coder therefore either sees `stop` before going to sleep, or is already asleep and gets woken. It can never fall asleep just after missing the signal.
- **Log after burnout**: the stop check in `print_status` happens while holding `log_mutex`, and the burnout line is printed under the same mutex, so no coder can print a line after "burned out".

### Lock ordering

When both are needed, `log_mutex` is always taken **before** `scheduler.mutex` (`print_status` → `sim_stopped`), and logging is never done while holding the scheduler mutex. Dongle mutexes are only locked after the scheduler mutex has confirmed the dongles are free, so locking them never blocks. This fixed order prevents deadlocks between the program's own mutexes.

## Resources

### References

- [POSIX threads overview (`man 7 pthreads`)](https://man7.org/linux/man-pages/man7/pthreads.7.html)
- [`pthread_cond_wait` / `pthread_cond_timedwait` manual](https://man7.org/linux/man-pages/man3/pthread_cond_wait.3p.html)
- [Dining philosophers problem](https://en.wikipedia.org/wiki/Dining_philosophers_problem): the classic problem Codexion is based on
- [Deadlock and Coffman's conditions](https://en.wikipedia.org/wiki/Deadlock)
- [Earliest Deadline First scheduling](https://en.wikipedia.org/wiki/Earliest_deadline_first_scheduling)
- [Binary heap](https://en.wikipedia.org/wiki/Binary_heap)

### Use of AI

AI (Claude) was used as a mentor and reviewer during this project:

- **Reviewing the project against the subject**: listing missing requirements (log format, Makefile, README, single-coder case, argument validation).
- **Explaining concepts**: mutexes, condition variables, broadcast vs signal, lost wake-ups, binary heaps (`heapify_up`, `heapify_down`, removing from the middle of a heap), FIFO vs EDF, Makefile rules and `.PHONY`.
- **Debugging and testing**: running the program with different parameters to find bugs (wrong sleep durations, the single-coder case, coders compiling one at a time because of a single global queue), and checking memory with AddressSanitizer.
- **Scheduler redesign**: guidance on the `is_my_turn` rule that lets non-neighboring coders compile in parallel while keeping the arbitration fair.
- **Norm formatting**: fixing spacing, tab and empty-line Norm errors.
- **Writing this README.**

The code was written by me, step by step, with explanations from the AI. Every part was reviewed and tested, and I can explain all of it.
