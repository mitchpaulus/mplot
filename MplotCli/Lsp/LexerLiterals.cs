using System.Text;
using Antlr4.Runtime.Atn;

namespace MplotCli.Lsp;

/// <summary>
/// Every fixed string the lexer can match as a whole token, read from the lexer's ATN.
/// The vocabulary's literal names only cover tokens that are a single literal; this also
/// covers rules with alternatives, e.g. GRID : 'grid' | 'g'.
/// </summary>
internal static class LexerLiterals
{
    // Stops recursive lexer rules, which never end in a fixed string anyway.
    private const int MaxRuleDepth = 16;

    public static List<string> All()
    {
        List<string> literals = new();

        // The default mode's start state has one epsilon transition to each non-fragment rule.
        foreach (Transition rule in MplotLexer._ATN.modeToStartState[0].TransitionsArray)
        {
            Walk(rule.target, new StringBuilder(), new Stack<ATNState>(), new HashSet<string>(), literals);
        }

        return literals;
    }

    private static void Walk(ATNState state, StringBuilder text, Stack<ATNState> returns, HashSet<string> onPath, List<string> literals)
    {
        if (state is RuleStopState)
        {
            if (returns.Count == 0)
            {
                literals.Add(text.ToString());
                return;
            }

            ATNState follow = returns.Pop();
            Walk(follow, text, returns, onPath, literals);
            returns.Push(follow);
            return;
        }

        // Being in the same state with the same pending returns means a loop, e.g. '-'*.
        // Only the paths that skip the loop are fixed strings.
        string config = $"{state.stateNumber}:{string.Join(',', returns.Select(s => s.stateNumber))}";
        if (!onPath.Add(config)) return;

        foreach (Transition transition in state.TransitionsArray)
        {
            switch (transition)
            {
                case RuleTransition rule when returns.Count < MaxRuleDepth:
                    returns.Push(rule.followState);
                    Walk(rule.target, text, returns, onPath, literals);
                    returns.Pop();
                    break;
                case AtomTransition atom:
                    int length = text.Length;
                    text.Append(char.ConvertFromUtf32(atom.token));
                    Walk(atom.target, text, returns, onPath, literals);
                    text.Length = length;
                    break;
                case { IsEpsilon: true } and not RuleTransition:
                    Walk(transition.target, text, returns, onPath, literals);
                    break;
                // Sets, ranges and wildcards match more than one string.
            }
        }

        onPath.Remove(config);
    }
}
