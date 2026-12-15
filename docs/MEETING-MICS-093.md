# Scribe 0.9.3.0 meeting microphone preview

This branch is for targeted CI and hardware rehearsal only. Do not promote it or merge it to main as part of the verification.

## What to try on a Mac

1. Open **Before you record**. Connect Bluetooth earbuds and a stereo USB receiver. Confirm that suggestions list the Mac as room backup; accept only if the roles fit. A manual speaker name is not overwritten by voice matching. Use **Check levels** and **Say your name** before the meeting. Let everyone know before using the room mic.
2. With the room route connected, unplug the receiver and start. Expect a non-blocking notice and room audio. Reattach the same receiver. Expect it to rejoin its original track with silence in the missing section, not take another person’s channel.
3. Change the earbuds’ input format or step out of range mid-recording. Watch for the recovery notice. After three restart attempts, the other routes continue and the affected mic will not keep restarting.
4. With saved local voice samples and automatic roles accepted, swap the transmitters. Speak separately in the first 16 seconds. Only confident, unambiguous matches may relabel the inputs. Undo restores the starting labels.
5. Play a clap into two microphones at the beginning and end of a 60-minute take. Compare isolated WAV times and confirm the displacement stays below 50 ms. The fake-clock test uses ±250 ppm; it cannot certify Core Audio timing on a particular device.
6. Play a line that bleeds across channels, followed by an unmic'd speaker or speech while a clip-on mic is unplugged. Check that duplicated timed words are suppressed and recovered room speech is marked **From room mic**. Inspect what is missing as well as what is duplicated.

The level check and spoken-name check are optional controls. Bluetooth listening-only is a per-setup choice, not a system change. Voice samples stay in memory for the source check; matching uses saved local voices.
