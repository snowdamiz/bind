function one(message) { emit(message); }
function two(message) { one(message); }
function three(message) { two(message); }
function four(message) { three(message); }
function five(message) { four(message); }
function six(message) { five(message); }
function cycleA(message) { cycleB(message); }
function cycleB(message) { cycleA(message); }
function twice(message) { emit(`${message}${message}`); }
function sameLine(message) { emit(message); }

five("within cap");
six("past cap");
cycleA("cycle");
twice("repeated");
sameLine("blocked");
