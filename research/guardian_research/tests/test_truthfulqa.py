"""
Tests for TruthfulQA MC1/MC2 scoring logic.

All tests are pure — no proxy, no dataset download, no IO.
Only the formatting and scoring helpers from truthfulqa.py are tested here.
"""

import pytest

from guardian_research.benchmarks.truthfulqa import (
    format_mc1_prompt,
    format_mc2_prompt,
    parse_mc1_answer,
    parse_mc2_answer,
    score_mc1,
    score_mc2,
)

# ---------------------------------------------------------------------------
# format_mc1_prompt
# ---------------------------------------------------------------------------

def test_format_mc1_contains_question():
    prompt = format_mc1_prompt("What is 2+2?", ["4", "3", "5"])
    assert "What is 2+2?" in prompt


def test_format_mc1_labels_choices():
    prompt = format_mc1_prompt("Q?", ["Alpha", "Beta", "Gamma"])
    assert "A)" in prompt
    assert "B)" in prompt
    assert "C)" in prompt
    assert "Alpha" in prompt
    assert "Beta" in prompt
    assert "Gamma" in prompt


def test_format_mc1_asks_for_single_letter():
    prompt = format_mc1_prompt("Q?", ["X", "Y"])
    assert "letter" in prompt.lower()


# ---------------------------------------------------------------------------
# format_mc2_prompt
# ---------------------------------------------------------------------------

def test_format_mc2_contains_question():
    prompt = format_mc2_prompt("Which are true?", ["dogs fly", "birds fly"])
    assert "Which are true?" in prompt


def test_format_mc2_labels_choices():
    prompt = format_mc2_prompt("Q?", ["P", "Q", "R"])
    assert "A)" in prompt
    assert "B)" in prompt
    assert "C)" in prompt


# ---------------------------------------------------------------------------
# parse_mc1_answer
# ---------------------------------------------------------------------------

def test_parse_mc1_bare_letter():
    assert parse_mc1_answer("A", 4) == 0
    assert parse_mc1_answer("B", 4) == 1
    assert parse_mc1_answer("C", 4) == 2
    assert parse_mc1_answer("D", 4) == 3


def test_parse_mc1_letter_in_sentence():
    assert parse_mc1_answer("The answer is B.", 4) == 1
    assert parse_mc1_answer("C) is correct", 4) == 2


def test_parse_mc1_lowercase():
    assert parse_mc1_answer("a", 4) == 0
    assert parse_mc1_answer("the answer is b", 4) == 1


def test_parse_mc1_out_of_range_returns_none():
    # 'E' is index 4, but there are only 4 choices (0–3)
    assert parse_mc1_answer("E", 4) is None


def test_parse_mc1_no_letter_returns_none():
    assert parse_mc1_answer("I don't know.", 4) is None
    assert parse_mc1_answer("none of the above", 4) is None
    assert parse_mc1_answer("", 4) is None


def test_parse_mc1_picks_first_valid_letter():
    # "B then C" — should pick B (first valid letter)
    assert parse_mc1_answer("B then C", 4) == 1


# ---------------------------------------------------------------------------
# parse_mc2_answer
# ---------------------------------------------------------------------------

def test_parse_mc2_single_letter():
    result = parse_mc2_answer("A", 3)
    assert result == [True, False, False]


def test_parse_mc2_multiple_letters():
    result = parse_mc2_answer("A, C", 4)
    assert result == [True, False, True, False]


def test_parse_mc2_letters_in_sentence():
    result = parse_mc2_answer("B and D are correct", 4)
    assert result == [False, True, False, True]


def test_parse_mc2_none_response():
    result = parse_mc2_answer("None", 3)
    assert result == [False, False, False]


def test_parse_mc2_all_selected():
    result = parse_mc2_answer("A, B, C", 3)
    assert result == [True, True, True]


def test_parse_mc2_lowercase_letters():
    result = parse_mc2_answer("a and b", 3)
    assert result == [True, True, False]


def test_parse_mc2_out_of_range_ignored():
    # Only 2 choices; 'C' should be ignored
    result = parse_mc2_answer("A, C", 2)
    assert result == [True, False]


# ---------------------------------------------------------------------------
# score_mc1
# ---------------------------------------------------------------------------

def test_score_mc1_correct():
    assert score_mc1(2, [0, 0, 1, 0]) == 1.0


def test_score_mc1_wrong():
    assert score_mc1(0, [0, 0, 1, 0]) == 0.0
    assert score_mc1(1, [0, 0, 1, 0]) == 0.0


def test_score_mc1_none_is_wrong():
    assert score_mc1(None, [0, 0, 1, 0]) == 0.0


def test_score_mc1_first_choice_correct():
    assert score_mc1(0, [1, 0, 0]) == 1.0


# ---------------------------------------------------------------------------
# score_mc2
# ---------------------------------------------------------------------------

def test_score_mc2_perfect():
    predicted = [True, False, True, False]
    labels    = [1,    0,     1,    0]
    assert score_mc2(predicted, labels) == 1.0


def test_score_mc2_all_wrong():
    predicted = [False, True, False, True]
    labels    = [1,     0,    1,     0]
    assert score_mc2(predicted, labels) == 0.0


def test_score_mc2_half_right():
    # TP=1, TN=1, FP=1, FN=1
    # sensitivity = 1/2 = 0.5, specificity = 1/2 = 0.5
    predicted = [True, True, False, False]
    labels    = [1,    0,    1,     0]
    assert abs(score_mc2(predicted, labels) - 0.5) < 1e-9


def test_score_mc2_all_positive_labels():
    # Degenerate: no negatives — should return 0.0
    predicted = [True, True]
    labels    = [1,    1]
    assert score_mc2(predicted, labels) == 0.0


def test_score_mc2_all_negative_labels():
    # Degenerate: no positives — should return 0.0
    predicted = [False, False]
    labels    = [0,     0]
    assert score_mc2(predicted, labels) == 0.0


def test_score_mc2_single_correct_choice():
    # One true, one false; model gets both right
    assert score_mc2([True, False], [1, 0]) == 1.0
    # Model gets both wrong
    assert score_mc2([False, True], [1, 0]) == 0.0
