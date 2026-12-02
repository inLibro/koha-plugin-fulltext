requires 'Digest::SHA';
requires 'File::Temp';
requires 'HTML::TreeBuilder';
requires 'JSON';
requires 'LWP::UserAgent';
requires 'MIME::Base64';
requires 'Try::Tiny';

on 'test' => sub {
    requires 'HTTP::Response';
    requires 'Test::Exception';
    requires 'Test::MockModule';
    requires 'Test::MockObject';
    requires 'Test::Mojo';
    requires 'Test::NoWarnings';
};
