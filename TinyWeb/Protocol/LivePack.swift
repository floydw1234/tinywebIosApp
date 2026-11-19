import Foundation

/// The built-in live-games pack: trivia questions,
/// pictionary words, charades prompts. Generated from
/// live-pack.json (sha256
/// 610be7ef2d233486ee002dc70220811e31e29469ab9ffda6ffb63ff219c5ae2f)
/// — regenerate, never hand-edit. Identical data ships
/// in the Android app; the pick vectors are pinned in
/// tests on both platforms.
public struct TriviaQuestion: Equatable {
    public let q: String
    public let choices: [String]
    public let answer: Int
    public init(q: String, choices: [String], answer: Int) {
        self.q = q
        self.choices = choices
        self.answer = answer
    }
}

public enum LivePack {

    public static let trivia: [TriviaQuestion] = [
        TriviaQuestion(q: "Which planet is known as the Red Planet?", choices: ["Venus", "Mars", "Jupiter", "Mercury"], answer: 1),
        TriviaQuestion(q: "How many sides does a hexagon have?", choices: ["Five", "Seven", "Six", "Eight"], answer: 2),
        TriviaQuestion(q: "What is the largest ocean on Earth?", choices: ["Atlantic", "Indian", "Arctic", "Pacific"], answer: 3),
        TriviaQuestion(q: "Which animal is called the king of the jungle?", choices: ["Tiger", "Lion", "Elephant", "Gorilla"], answer: 1),
        TriviaQuestion(q: "How many minutes are in three hours?", choices: ["120", "150", "180", "210"], answer: 2),
        TriviaQuestion(q: "What do bees make?", choices: ["Milk", "Silk", "Honey", "Wax candles"], answer: 2),
        TriviaQuestion(q: "Which instrument has 88 keys?", choices: ["Guitar", "Piano", "Harp", "Accordion"], answer: 1),
        TriviaQuestion(q: "What is the tallest land animal?", choices: ["Horse", "Elephant", "Giraffe", "Camel"], answer: 2),
        TriviaQuestion(q: "In which sport would you use a shuttlecock?", choices: ["Tennis", "Badminton", "Squash", "Cricket"], answer: 1),
        TriviaQuestion(q: "What color do you get by mixing blue and yellow paint?", choices: ["Purple", "Orange", "Green", "Brown"], answer: 2),
        TriviaQuestion(q: "How many legs does a spider have?", choices: ["Six", "Eight", "Ten", "Twelve"], answer: 1),
        TriviaQuestion(q: "Which month has an extra day in a leap year?", choices: ["January", "February", "March", "April"], answer: 1),
        TriviaQuestion(q: "What is the main ingredient in guacamole?", choices: ["Tomato", "Avocado", "Onion", "Pepper"], answer: 1),
        TriviaQuestion(q: "Which country is home to the kangaroo?", choices: ["India", "Brazil", "Australia", "Kenya"], answer: 2),
        TriviaQuestion(q: "How many colors are in a rainbow?", choices: ["Five", "Six", "Seven", "Eight"], answer: 2),
        TriviaQuestion(q: "What do you call a baby frog?", choices: ["Cub", "Tadpole", "Pup", "Froglet only"], answer: 1),
        TriviaQuestion(q: "Which gas do plants absorb from the air?", choices: ["Oxygen", "Nitrogen", "Carbon dioxide", "Helium"], answer: 2),
        TriviaQuestion(q: "What is the fastest land animal?", choices: ["Lion", "Horse", "Cheetah", "Gazelle"], answer: 2),
        TriviaQuestion(q: "How many players from one soccer team are on the field at once?", choices: ["Nine", "Ten", "Eleven", "Twelve"], answer: 2),
        TriviaQuestion(q: "Which shape has three sides?", choices: ["Square", "Triangle", "Pentagon", "Circle"], answer: 1),
        TriviaQuestion(q: "What is the largest mammal in the world?", choices: ["African elephant", "Blue whale", "Giraffe", "Hippo"], answer: 1),
        TriviaQuestion(q: "Which season comes after summer?", choices: ["Winter", "Spring", "Autumn", "Monsoon"], answer: 2),
        TriviaQuestion(q: "How many cents are in a dollar?", choices: ["50", "100", "25", "200"], answer: 1),
        TriviaQuestion(q: "What do caterpillars turn into?", choices: ["Bees", "Butterflies", "Beetles", "Moths only"], answer: 1),
        TriviaQuestion(q: "Which is the longest river in the world?", choices: ["Amazon", "Yangtze", "Mississippi", "Nile"], answer: 3),
        TriviaQuestion(q: "What is the freezing point of water in Fahrenheit?", choices: ["0 degrees", "32 degrees", "50 degrees", "100 degrees"], answer: 1),
        TriviaQuestion(q: "Which fruit keeps the doctor away, according to the saying?", choices: ["Banana", "Orange", "Apple", "Pear"], answer: 2),
        TriviaQuestion(q: "How many strings does a standard guitar have?", choices: ["Four", "Five", "Six", "Seven"], answer: 2),
        TriviaQuestion(q: "What is a group of wolves called?", choices: ["Herd", "Pack", "Flock", "Swarm"], answer: 1),
        TriviaQuestion(q: "Which metal is liquid at room temperature?", choices: ["Iron", "Mercury", "Copper", "Tin"], answer: 1),
        TriviaQuestion(q: "How many wheels does a tricycle have?", choices: ["Two", "Three", "Four", "One"], answer: 1),
        TriviaQuestion(q: "Which bird cannot fly but swims in the ocean?", choices: ["Ostrich", "Kiwi", "Penguin", "Emu"], answer: 2),
        TriviaQuestion(q: "What is the capital of France?", choices: ["London", "Paris", "Rome", "Madrid"], answer: 1),
        TriviaQuestion(q: "How many days are in a leap year?", choices: ["365", "366", "364", "367"], answer: 1),
        TriviaQuestion(q: "Which organ pumps blood through the body?", choices: ["Liver", "Brain", "Heart", "Lung"], answer: 2),
        TriviaQuestion(q: "What do you call the study of living things?", choices: ["Geology", "Biology", "Astronomy", "Chemistry"], answer: 1),
        TriviaQuestion(q: "Which planet is closest to the Sun?", choices: ["Venus", "Earth", "Mercury", "Mars"], answer: 2),
        TriviaQuestion(q: "How many continents are there on Earth?", choices: ["Five", "Six", "Seven", "Eight"], answer: 2),
        TriviaQuestion(q: "What is the hardest natural substance?", choices: ["Gold", "Iron", "Diamond", "Quartz"], answer: 2),
        TriviaQuestion(q: "Which animal has black and white stripes?", choices: ["Tiger", "Zebra", "Skunk only", "Panda"], answer: 1),
        TriviaQuestion(q: "In bowling, how many pins are set up?", choices: ["Eight", "Nine", "Ten", "Twelve"], answer: 2),
        TriviaQuestion(q: "What is the main language of Brazil?", choices: ["Spanish", "Portuguese", "French", "Italian"], answer: 1),
        TriviaQuestion(q: "How many holes are played in a standard round of golf?", choices: ["9", "12", "18", "24"], answer: 2),
        TriviaQuestion(q: "Which sense do you use to taste food?", choices: ["Sight", "Hearing", "Taste", "Smell"], answer: 2),
        TriviaQuestion(q: "What does a thermometer measure?", choices: ["Weight", "Temperature", "Speed", "Pressure"], answer: 1),
        TriviaQuestion(q: "Which tree produces acorns?", choices: ["Pine", "Oak", "Maple", "Birch"], answer: 1),
        TriviaQuestion(q: "How many teeth does an adult human usually have?", choices: ["28", "30", "32", "36"], answer: 2),
        TriviaQuestion(q: "What is the largest desert in the world?", choices: ["Sahara", "Gobi", "Antarctic desert", "Arabian"], answer: 2),
        TriviaQuestion(q: "Which game uses a board with 64 squares and kings and queens?", choices: ["Checkers", "Chess", "Backgammon", "Go"], answer: 1),
        TriviaQuestion(q: "What do honeybees collect from flowers?", choices: ["Water", "Seeds", "Nectar", "Leaves"], answer: 2),
        TriviaQuestion(q: "How many symphonies did Beethoven compose?", choices: ["Five", "Seven", "Nine", "Twelve"], answer: 2),
        TriviaQuestion(q: "Which is the smallest planet in our solar system?", choices: ["Mars", "Mercury", "Pluto", "Venus"], answer: 1),
        TriviaQuestion(q: "What is the currency of Japan?", choices: ["Won", "Yuan", "Yen", "Ringgit"], answer: 2),
        TriviaQuestion(q: "Which animal is known for building dams?", choices: ["Otter", "Beaver", "Muskrat", "Platypus"], answer: 1),
        TriviaQuestion(q: "How many ounces are in a pound?", choices: ["12", "14", "16", "20"], answer: 2),
        TriviaQuestion(q: "What is the tallest mountain on Earth?", choices: ["K2", "Everest", "Kilimanjaro", "Denali"], answer: 1),
        TriviaQuestion(q: "Which vitamin does sunlight help the body make?", choices: ["Vitamin A", "Vitamin C", "Vitamin D", "Vitamin B12"], answer: 2),
        TriviaQuestion(q: "What do you call a house made of ice blocks?", choices: ["Yurt", "Igloo", "Tepee", "Cabin"], answer: 1),
        TriviaQuestion(q: "How many edges does a cube have?", choices: ["8", "10", "12", "6"], answer: 2),
        TriviaQuestion(q: "Which instrument tells direction using a magnetic needle?", choices: ["Barometer", "Compass", "Sextant", "Altimeter"], answer: 1),
    ]

    public static let pictionaryWords: [String] = [
        "bicycle",
        "birthday cake",
        "lighthouse",
        "snowman",
        "airplane",
        "guitar",
        "elephant",
        "umbrella",
        "campfire",
        "sailboat",
        "windmill",
        "toothbrush",
        "butterfly",
        "volcano",
        "skateboard",
        "pineapple",
        "telescope",
        "octopus",
        "waterfall",
        "hot air balloon",
        "kangaroo",
        "fireworks",
        "treehouse",
        "penguin",
        "tractor",
        "rainbow",
        "scissors",
        "honeybee",
        "castle",
        "swimming pool",
        "banjo",
        "snowflake",
        "dragon",
        "picnic basket",
        "Ferris wheel",
        "whale",
        "mountain cabin",
        "ice cream cone",
        "train",
        "spider web",
        "key and lock",
        "sunflower",
        "helicopter",
        "mermaid",
        "camp tent",
        "violin",
        "dolphin",
        "sandcastle",
        "mailbox",
        "rocket ship",
        "gingerbread house",
        "flamingo",
        "wheelbarrow",
        "accordion",
        "cactus",
        "pirate ship",
        "snow globe",
        "ladder",
        "popcorn",
        "water slide",
    ]

    public static let charadesPrompts: [String] = [
        "brushing your teeth",
        "riding a horse",
        "playing the piano",
        "fishing",
        "baking a cake",
        "changing a tire",
        "milking a cow",
        "climbing a mountain",
        "playing tennis",
        "washing a dog",
        "building a snowman",
        "flying a kite",
        "singing in the shower",
        "raking leaves",
        "playing video games",
        "tying your shoes",
        "mowing the lawn",
        "painting a wall",
        "blowing out candles",
        "swimming",
        "playing the drums",
        "making a sandwich",
        "riding a roller coaster",
        "shoveling snow",
        "juggling",
        "walking a tightrope",
        "playing basketball",
        "ironing a shirt",
        "planting a garden",
        "rocking a baby",
        "playing the violin",
        "carving a pumpkin",
        "surfing",
        "knitting a sweater",
        "playing chess",
        "blowing bubbles",
        "skipping rope",
        "hammering a nail",
        "playing golf",
        "wrapping a present",
        "doing push-ups",
        "conducting an orchestra",
        "milking a goat",
        "chopping wood",
        "playing the trumpet",
        "feeding chickens",
        "ice skating",
        "shooting a bow and arrow",
        "making pancakes",
        "walking the dog",
        "playing hide and seek",
        "rowing a boat",
        "climbing a tree",
        "playing the harmonica",
        "vacuuming",
        "shooting a basketball free throw",
        "herding sheep",
        "tightening a bolt",
        "playing cards",
        "catching a fish",
    ]

    /// The dominoes derived stream, reused: SHA256 blocks
    /// of (gameId || counter u32le), consumed byte by
    /// byte, driving a Fisher-Yates shuffle of [0..<count].
    /// The first `picks` entries of the shuffle are the
    /// game's questions / words / prompts, in order.
    public static func pickIndices(gameId: Data, count: Int, picks: Int) -> [Int] {
        var stream: [UInt8] = []
        var counter: UInt32 = 0
        func nextByte() -> Int {
            if stream.isEmpty {
                var input = gameId
                for i in 0..<4 {
                    input.append(UInt8((counter >> (8 * UInt32(i))) & 0xff))
                }
                stream = [UInt8](Digests.sha256(input))
                counter += 1
            }
            return Int(stream.removeFirst())
        }
        var all = [Int](0..<count)
        if count > 1 {
            for i in stride(from: count - 1, through: 1, by: -1) {
                let j = nextByte() % (i + 1)
                all.swapAt(i, j)
            }
        }
        return Array(all.prefix(picks))
    }
}
