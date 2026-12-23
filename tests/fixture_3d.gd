extends Node3D

# Minimal 3D test fixture with physics body, custom script vars, and RNG.
var hp: int = 3
var has_key: bool = false
var inventory: Array = ["potion"]
var stats: Dictionary = {"score": 0, "combo": 1}
var rng: RandomNumberGenerator = RandomNumberGenerator.new()

func _ready() -> void:
	rng.seed = 42
