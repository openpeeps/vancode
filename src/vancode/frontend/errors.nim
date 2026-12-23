## VanCode - A fast, extensible bytecode generator and VM for building
## Domain-Specific Languages (DSLs), or general-purpose programming language
##
## Powered by Nim.
##
## (c) iLiquid, 2019-2020
##     https://github.com/liquidev/
##
## (c) 2025 George Lemon | MIT License
##          Made by Humans from OpenPeeps
##          https://github.com/openpeeps/vancode

## This module defines the various error messages used by the interpreter. These
## are used for error reporting throughout the interpreter, and are formatted
## using the ErrorFmt constant, which defines the format for error messages. The
## error messages themselves are defined as constants, and can be used throughout
## the interpreter for consistent error reporting.

const
  ErrorFmt* = "$1($2:$3): $4"
    ## `file(line:col): message` envelope used when reporting with a source position (empty file allowed).

  # lex errors
  ErrUnknownOperator* = "unknown operator: '$1'"
  ErrUntermStringLit* = "unterminated string literal"
  ErrUntermStroppedIdent* = "unterminated stropped identifier"
  ErrUnexpectedChar* = "unexpected character: '$1'"
  ErrXExpectedGotY* = "$1 expected, got $2"
  ErrOpExpectedGotY* = "'$1' expected, got $2"

  # parse errors
  ErrUnmatchedParen* = "right paren ')' expected"
  ErrGenericIllegalInProcType* = "generic params are not allowed in proc types"
  ErrAssignOpExpected* = "assignment operator '=' expected, got '$1'"
  ErrMissingToken* = "missing '$1'"
  ErrXExpected* = [
    1: "'$#' expected",
    2: "'$#' or '$#' expected",
  ]
  ErrProcNameExpected* = "proc name expected"
  ErrProcParamsExpected* = "proc params expected"

  # compile errors
  ErrShadowResult* = "variable shadows implicit 'result' variable"
  ErrLocalRedeclaration* = "'$1' is already declared in this scope"
  ErrGlobalRedeclaration* = "'$1' is already declared"
  ErrUndefinedReference* = "undeclared identifier `$1`"
  ErrImmutableReassignment* = "immutable variable '$1' cannot be reassigned"
  ErrTypeMismatch* = "type mismatch: got <$1>, but expected <$2>"
  ErrTypeMismatchChoice* = "type mismatch: got <$1>, but expected one of:$2"
  ErrNotAProc* = "'$1' is not a function"
  ErrCoroNeedsAwait* =
    "'$1' is an async function, so it cannot be called directly: use " &
    "'await $1(...)' for its result, or 'dispatch($1, ...)' for the coroutine"
  ErrInvalidField* = "'$1' is not a valid field"
  ErrAmbiguousType* =
    "'$1' is declared in more than one imported file: $2. Import one with " &
    "'as' and refer to it as 'alias.$1'"
  ErrDuplicateImportAlias* = "import alias '$1' is already used"
  ErrDuplicateEnumField* =
    "'$1' is already declared in enum '$2'"
  ErrEnumFieldValue* =
    "enum field '$1' needs a string value after '='"
  ErrInvalidReceiver* = "'$1' is not a valid receiver"
  ErrNonExistentField* = "field '$1' does not exist for <$2>"
  ErrInvalidAssignment* = "cannot assign to '$1'"
  ErrTypeIsNotAnObject* = "'$1' is not an object type"
  ErrObjectFieldsMustBeInitialized* = "all object fields must be initialized"
  ErrFieldInitMustBeAColonExpr* =
    "field initializer must be a colon expression: 'a: b'"
  ErrValueIsVoid* = "value does not have a valid type (its type is <void>)"
  ErrOnlyUsableInABlock* =
    "'$1' can only be used inside a loop or a block statement"
  ErrOnlyUsableInALoop* = "'$1' can only be used inside a loop"
  ErrOnlyUsableInAProc* = "'$1' can only be used inside a proc"
  ErrOnlyUsableInAMacro* = "'$1' can only be used inside a macro"
  ErrOnlyUsableInAnIterator* = "'$1' can only be used inside an iterator"
  ErrOnlyUsableInACoroutine* = "'$1' can only be used inside a coroutine"
  ErrVarMustHaveValue* = "variable must have a value"
  ErrIterMustHaveYieldType* = "iterator must have a non-void yield type"
  ErrCoroMustHaveReturnType* = "coroutine must have a non-void return type"
  ErrSymKindMismatch* = "$1 expected, but got $2"
  ErrInvalidSymName* = "'$1' is not a valid symbol name"
  ErrCouldNotInferGeneric* =
    "could not infer generic params for '$1'. specify them explicitly"
  ErrNotGeneric* = "'$1' is not generic"
  ErrGenericArgLenMismatch* = "got $1 generic arguments, but expected $2"
  ErrUseOrDiscard* = "expression $1 is of type `$2` and has to be used or discarded"
  ErrCannotDiscardVoid* = "expression '$1' of type `void` cannot be discarded"
  ErrExportOnlyTopLevel* = "exporting symbols is only allowed at the top level"
  ErrImportOnlyTopLevel* = "importing modules is only allowed at the top level"
  WarnEmptyStmt* = "Empty statement is redundant"
  WarnModuleAlreadyImported* = "Module '$1' is already imported"
  ErrTypeNotConcrete* = "type `$1` is not concrete"
  
  ErrBadIndentation* = "Bad indentation"
  ErrUnexpectedToken* = "Unexpected token: `$1`"

  ErrPolicyViolation* = "this feature is disabled by compilation policy: $1"

  ErrImportError* = "$1"
