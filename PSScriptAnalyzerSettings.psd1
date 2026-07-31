@{
    # CI gate: anything at these severities fails the build.
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # Colored console output for humans is intentional in these CLI tools.
        'PSAvoidUsingWriteHost',
        # Internal helper functions (Assert-That etc.) are not exported cmdlets.
        'PSUseApprovedVerbs'
    )
}
