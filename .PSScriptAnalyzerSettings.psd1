@{
    Severity = @('Error', 'Warning')

    Rules = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.0', '7.4')
        }

        PSReviewUnusedParameter = @{
            CommandsToTraverse = @(
                'BeforeDiscovery',
                'BeforeAll',
                'AfterAll',
                'BeforeEach',
                'AfterEach',
                'Describe',
                'Context',
                'It'
            )
        }
    }
}
