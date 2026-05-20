QC Spec in priority order
Critical:

Functional Tests as Subscores — grader must have functional/E2E tests as subscores, not just config/file existence checks
Functional Subscore Variance — functional subscores must vary across rollouts, otherwise no training signal
Grader Completeness — grader must test everything asked in the prompt
Grader Fairness — grader must accept all valid solution approaches, not just one specific implementation
Task Clarity — task must be clear and unambiguous, no vague requirements
Grader Determinism — no race conditions or timing issues causing correct solutions to randomly fail
Prompt-Grader Alignment — grader must not enforce stricter requirements than prompt language implies
Task Realism — scenario must be realistic, something that would actually happen in a real DevOps environåment
Cohesive Task — task must be one cohesive problem, not a laundry list of unrelated subtasks
No Undisclosed Requirements — grader must not check for things not in task.yaml and not discoverable in the environment
          
Error:
No Binary Bundling — subscores should not bundle unrelated checks where one failure zeros everything, a bundled subscore should have semantic meaning.
No Hardcoded Values — grader should not have hardcoded expected values not specified in prompt
Equal Weights — all subscores must have equal weights (1/N)
Incremental Rewards — subscores must represent real progress toward the goal, not trivial prerequisites
No Dead Weights — no subscores that are always 0 across all rollouts
No Documentation Subscores — no subscores asking agent to write docs (subjective, gameable)
No Answer Leakage — no solution hints in agent-accessible files

Failures Are Legitimate — failures must be caused by agent mistakes, not infra/grader bugs
Failure Diversity — failures should have different root causes, not all the same
Passes Are Legitimate — passing agents must have actually solved the task, not gamed the grader