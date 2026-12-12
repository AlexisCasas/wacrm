# FLOW-02 — Long media sequences can be cut by Meta rate limits (open, not fixed)

A flow that sends dozens of images back to back to one contact can hit Meta error `131056` (business–consumer pair rate limit). The send error ends the run, so the remaining images are never sent. Connection errors have the same effect, less often.

Seen during the FLOW-01 audit; it did not cause FLOW-01. Directions to evaluate: spacing between media sends, retry only for errors that are certainly `not_sent`, or shorter sequences.
