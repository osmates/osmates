import ArgumentParser
import OSMatesClients
import OSMatesPlatform

extension CompletionKind {
    static func names(_ names: NameCompletion) -> CompletionKind {
        .custom { words, index, _ in
            guard CommandBuild.own.build != nil else { return [] }
            let shell: NameCompletion.Shell? =
                switch CompletionShell.requesting {
                case .some(.bash): .bash
                case .some(.zsh): .zsh
                case .some(.fish): .fish
                default: nil
                }
            return await names.candidates(completing: index, of: words, in: shell, from: makeService()) {
                ProcessStart.isLaunched("osmatesd")
            }
        }
    }
}
