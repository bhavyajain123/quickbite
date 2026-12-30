const Food = require("../models/Food");
const { classifyFood } = require("./recommendationService");

const MOODS = {
  hungry: { words: /burger|pizza|biryani|rice|thali|pasta|meal|noodles|paratha|roll|wrap/, reason: "Filling enough for a big hunger" },
  comfort: { words: /pizza|pasta|biryani|dal|rice|paneer|cheese|butter|burger|khichdi|soup/, reason: "Classic comfort food" },
  healthy: { words: /salad|fruit|bowl|grill|sprout|soup|oats|yogurt|juice|tandoori|idli/, reason: "A lighter, healthier choice" },
  treat: { words: /dessert|cake|brownie|ice.?cream|chocolate|shake|sweet|gulab|kulfi|pastry|waffle/, reason: "A sweet treat for you" },
  adventure: { words: /spicy|schezwan|peri|tikka|korean|thai|momos|chilli|chili|mexican|tandoori/, reason: "Something bold to try" },
  light: { words: /salad|sandwich|soup|wrap|idli|dosa|fruit|juice|yogurt|raita/, reason: "Light on the stomach" },
};
const HOT = /spicy|chilli|chili|schezwan|peri|vindaloo|hot\b|pepper|masala/;
const DESSERT = /dessert|cake|brownie|ice.?cream|chocolate|sweet|gulab|kulfi|pastry|waffle/;

const textOf = (food) =>
  `${food.name || ""} ${food.category || ""} ${food.description || ""}`.toLowerCase();

const badRequest = (message) => Object.assign(new Error(message), { status: 400 });

function readBudget(value) {
  const budget = Number(value);
  if (!Number.isFinite(budget) || budget <= 0) {
    throw badRequest("Please enter a valid budget.");
  }
  return budget;
}

const clamp = (value, min, max, fallback) =>
  Math.min(Math.max(Math.floor(Number(value)) || fallback, min), max);

// The same dish can be saved more than once; offer it once per restaurant.
function unique(foods) {
  const seen = new Set();
  return foods.filter((food) => {
    const key = `${String(food.name).trim().toLowerCase()}|${food.restaurant?._id || ""}`;
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

async function loadMenu(maxPrice, isVeg) {
  const foods = await Food.find({
    price: { $lte: maxPrice },
    isAvailable: { $ne: false },
  })
    .populate("restaurant", "name rating isOpen")
    .lean();

  return unique(foods).filter((food) => {
    // A dish whose type is unclear is never shown to someone who asked for veg.
    if (isVeg === true) return classifyFood(food) === "veg";
    if (isVeg === false) return classifyFood(food) === "non-veg";
    return true;
  });
}

function present(food, extra = {}) {
  const type = classifyFood(food);
  return {
    id: String(food._id),
    _id: String(food._id),
    name: food.name,
    description: food.description || "",
    image: food.image || "",
    price: Number(food.price),
    category: food.category || "Popular",
    restaurant: food.restaurant?.name || "QuickBite Restaurant",
    restaurantId: food.restaurant?._id ? String(food.restaurant._id) : undefined,
    rating: Number(food.restaurant?.rating) || 4,
    ...(type === "unknown" ? {} : { isVeg: type === "veg" }),
    ...extra,
  };
}

async function cravingPicks({ mood, budget, isVeg = null, spice, limit }) {
  const maxPrice = readBudget(budget);
  const wanted = MOODS[mood];
  const foods = await loadMenu(maxPrice, isVeg);

  return foods
    .map((food) => {
      const text = textOf(food);
      const reasons = [];
      let score = (Number(food.restaurant?.rating) || 4) * 4;

      if (wanted?.words.test(text)) {
        score += 30;
        reasons.push(wanted.reason);
      }
      if (spice === "hot") score += HOT.test(text) ? 15 : -10;
      if (spice === "mild") score += HOT.test(text) ? -15 : 5;
      if (spice === "hot" && HOT.test(text)) reasons.push("Has the spice you asked for");
      if (isVeg === true) reasons.push("Vegetarian");
      reasons.push(`Within your ₹${maxPrice} budget`);

      return { food, score, reasons };
    })
    .sort((a, b) => b.score - a.score || a.food.price - b.food.price)
    .slice(0, clamp(limit, 1, 12, 6))
    .map(({ food, reasons }) => present(food, { reasons: reasons.slice(0, 2) }));
}

// Takes foods in order while they fit the budget, one per category first.
function fillBudget(foods, budget, maxItems) {
  const picked = [];
  const categories = new Set();
  let total = 0;

  for (const onlyNewCategory of [true, false]) {
    for (const food of foods) {
      const category = String(food.category || "").toLowerCase();
      if (picked.length >= maxItems) break;
      if (picked.includes(food) || total + food.price > budget) continue;
      if (onlyNewCategory && categories.has(category)) continue;
      picked.push(food);
      categories.add(category);
      total += food.price;
    }
  }
  return { picked, total };
}

async function budgetCombo({ budget, isVeg = null, includeDessert, maxItems }) {
  const limit = readBudget(budget);
  const foods = (await loadMenu(limit, isVeg))
    .map((food) => {
      const dessert = DESSERT.test(textOf(food));
      const score =
        (Number(food.restaurant?.rating) || 4) +
        (MOODS.hungry.words.test(textOf(food)) ? 4 : 0) +
        (dessert ? (includeDessert ? 3 : -3) : 0);
      return { food, score };
    })
    .sort((a, b) => b.score - a.score || a.food.price - b.food.price)
    .map(({ food }) => food);

  const { picked, total } = fillBudget(foods, limit, clamp(maxItems, 1, 8, 3));
  return {
    items: picked.map((food) => present(food)),
    total,
    remainingBudget: limit - total,
  };
}

const memberIsVeg = (member) => {
  const diet = String(member.diet || "").toLowerCase();
  if (/non/.test(diet)) return false;
  if (/veg/.test(diet)) return true;
  return typeof member.isVeg === "boolean" ? member.isVeg : null;
};

const words = (value) =>
  String(value || "").toLowerCase().split(/[^a-z]+/).filter((word) => word.length > 2);

async function groupPicks({ members, budget, maxItems }) {
  if (!Array.isArray(members) || members.length === 0) {
    throw badRequest("Please add at least one group member.");
  }
  if (members.length > 20) throw badRequest("A group can have at most 20 members.");

  const limit = readBudget(budget);
  const foods = await loadMenu(limit, null);

  const people = members.map((member, index) => ({
    name: String(member.name || `Member ${index + 1}`).slice(0, 60),
    isVeg: memberIsVeg(member),
    likes: [...words(member.preference), ...words(member.favoriteCategory)].filter(
      (word) => !["any", "all", "food", "veg", "non"].includes(word)
    ),
  }));

  const canEat = (person, food) => person.isVeg !== true || classifyFood(food) === "veg";
  const likes = (person, food) => {
    const text = textOf(food);
    return canEat(person, food) && person.likes.some((word) => text.includes(word));
  };
  const scoreFor = (person, food) => (likes(person, food) ? 4 : canEat(person, food) ? 1 : 0);

  const ranked = foods
    .map((food) => ({ food, score: people.reduce((sum, p) => sum + scoreFor(p, food), 0) }))
    .filter(({ score }) => score > 0)
    .sort((a, b) => b.score - a.score || a.food.price - b.food.price)
    .map(({ food }) => food);

  // First give each person something they can eat, then fill what is left.
  const itemLimit = clamp(maxItems, 1, 20, 8);
  const first = [];
  let spent = 0;
  for (const person of people) {
    if (first.length >= itemLimit || first.some((food) => likes(person, food))) continue;
    const affordable = ranked.filter((food) => !first.includes(food) && spent + food.price <= limit);
    const choice =
      affordable.find((food) => likes(person, food)) ||
      (first.some((food) => canEat(person, food)) ? null : affordable.find((food) => canEat(person, food)));
    if (choice) {
      first.push(choice);
      spent += choice.price;
    }
  }
  const rest = fillBudget(ranked.filter((food) => !first.includes(food)), limit - spent, itemLimit - first.length);
  const picked = [...first, ...rest.picked];
  const total = spent + rest.total;

  return {
    recommendations: picked.map((food) => present(food, { quantity: 1 })),
    total,
    remainingBudget: limit - total,
    perPersonCost: Number((total / people.length).toFixed(2)),
    membersCount: people.length,
    totalBudget: limit,
    memberSuggestions: people.map((person) => {
      const best = picked.find((food) => likes(person, food)) || picked.find((food) => canEat(person, food));
      return {
        memberName: person.name,
        suggestion: best ? best.name : "Nothing on this menu fits this budget and diet.",
      };
    }),
  };
}

module.exports = { cravingPicks, budgetCombo, groupPicks };
