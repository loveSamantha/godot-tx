extends Node2D

# Minimal 2D test fixture to prove cross-dimension (2D + 3D) generality.
var coins: int = 0
var alive: bool = true
var tags: Array = ["start"]
var rng: RandomNumberGenerator = RandomNumberGenerator.new()

func _ready() -> void:
	rng.seed = 99
